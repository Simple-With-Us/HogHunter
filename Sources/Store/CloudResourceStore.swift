import Combine
import Foundation
import WidgetKit

@MainActor
final class CloudResourceStore: ObservableObject {
    struct WidgetSink {
        var read: () -> [CloudWidgetHost]
        var write: ([CloudWidgetHost], Bool) -> Bool
        var reload: () -> Void

        static let live = Self(read: CloudWidgetCache.read, write: CloudWidgetCache.write) {
            WidgetCenter.shared.reloadTimelines(ofKind: CloudWidgetCache.singleKind)
            WidgetCenter.shared.reloadTimelines(ofKind: CloudWidgetCache.groupKind)
        }
    }

    static let shared = CloudResourceStore(widgetSink: .live)
    private static let settingsKey = "cloudResourceSources.v1"
    private static let migrationKey = "cloudResourceSources.didImportWindows.v1"

    @Published private(set) var sources: [CloudResourceSource]
    @Published private(set) var builtInHosts: [CloudWidgetHost]
    @Published private(set) var readings: [UUID: CloudResourceReading] = [:]

    private let defaults: UserDefaults
    private let widgetSink: WidgetSink?
    private var cachedCloudHosts: [UUID: CloudWidgetHost]
    private let fetch: (URL) async throws -> WindowsResourceSnapshot
    private var generation = UUID()
    private var consumers: Set<UUID> = []
    private var lastWidgetReload: Date?
    private var lastBuiltInWrite: Date?
    private var pollTask: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, widgetSink: WidgetSink? = nil,
         fetch: @escaping (URL) async throws -> WindowsResourceSnapshot = WindowsResourceClient.fetch(endpoint:)) {
        self.defaults = defaults
        self.fetch = fetch
        self.widgetSink = widgetSink
        let cached = widgetSink?.read() ?? []
        builtInHosts = cached.filter(\.isBuiltIn)
        cachedCloudHosts = cached.filter { !$0.isBuiltIn }.reduce(into: [:]) { $0[$1.id] = $1 }
        let saved = CloudResourceSource.read(defaults.data(forKey: Self.settingsKey))
        #if os(macOS)
        if !defaults.bool(forKey: Self.migrationKey),
           let endpoint = defaults.string(forKey: WindowsResourceStore.endpointKey),
           saved.count < CloudResourceSource.limit {
            let name = defaults.string(forKey: WindowsResourceStore.displayNameKey) ?? "Windows Device"
            let migrated = (try? CloudResourceSource(name: name, platform: .windows, endpoint: endpoint))
                ?? (try? CloudResourceSource(name: "Windows Device", platform: .windows, endpoint: endpoint))
            if let migrated {
                let updated = saved.contains { $0.endpointID == migrated.endpointID } ? saved : saved + [migrated]
                if let data = try? JSONEncoder().encode(updated) {
                    defaults.set(data, forKey: Self.settingsKey)
                    defaults.set(true, forKey: Self.migrationKey)
                    sources = updated
                    return
                }
            }
        }
        #endif
        sources = saved
    }

    func setBuiltInHosts(_ hosts: [CloudWidgetHost], replacingConnection: Bool = false, now: Date = Date()) {
        let prior = builtInHosts
        let membershipChanged = prior.map(\.id) != hosts.map(\.id)
        let stateChanged = prior.map { $0.state(at: now) } != hosts.map { $0.state(at: now) }
        // Pairings use the same stable role IDs even when the machine changes.
        // Replace the on-disk figures now, even if a recent poll used its budget.
        let immediate = replacingConnection || membershipChanged || stateChanged
        guard prior != hosts || replacingConnection else { return }
        builtInHosts = hosts
        if immediate || lastBuiltInWrite.map({ now.timeIntervalSince($0) >= 15 }) != false {
            lastBuiltInWrite = now
            publishWidgets(forceReload: immediate, rewriteUnchanged: replacingConnection, now: now)
        }
    }

    func save(_ source: CloudResourceSource) throws {
        let index = sources.firstIndex(where: { $0.id == source.id })
        guard !sources.contains(where: { $0.id != source.id && $0.endpointID == source.endpointID }) else {
            throw CloudResourceSetupError.duplicate
        }
        var updated = sources
        if let index { updated[index] = source }
        else {
            guard updated.count < CloudResourceSource.limit else { throw CloudResourceSetupError.limit }
            updated.append(source)
        }
        try persist(updated)
    }

    func remove(_ id: UUID) throws {
        try persist(sources.filter { $0.id != id })
    }

    private func persist(_ updated: [CloudResourceSource]) throws {
        let encoded = try JSONEncoder().encode(updated)
        defaults.set(encoded, forKey: Self.settingsKey)
        let previous = sources
        sources = updated
        // Do not label a prior read as a reading from its replacement host.
        let reusableIDs = Set(updated.compactMap { new -> UUID? in
            guard let old = previous.first(where: { $0.id == new.id }),
                  old.endpointID == new.endpointID && old.platform == new.platform else { return nil }
            return new.id
        })
        readings = readings.filter { reusableIDs.contains($0.key) }
        cachedCloudHosts = cachedCloudHosts.filter { reusableIDs.contains($0.key) }
        publishWidgets(forceReload: true)
        restart()
    }

    func start(_ id: UUID) {
        let wasIdle = consumers.isEmpty
        consumers.insert(id)
        if wasIdle {
            if let widgetSink, widgetSink.read().filter({ !$0.isBuiltIn }).map(\.id) != sources.map(\.id) {
                publishWidgets(forceReload: true)
            }
            restart()
        }
    }

    func stop(_ id: UUID) {
        if consumers.remove(id) != nil, consumers.isEmpty { restart() }
    }

    func refresh() { restart() }

    private func restart() {
        pollTask?.cancel()
        pollTask = nil
        generation = UUID()
        guard !consumers.isEmpty, !sources.isEmpty else { return }
        let token = generation
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.poll(token: token)
                do { try await Task.sleep(for: .seconds(60)) }
                catch { break }
            }
        }
    }

    private enum ResultValue: Sendable {
        case sample(WindowsResourceSnapshot)
        case failure(CloudResourceReading.Status)
    }

    private func poll(token: UUID) async {
        let fetch = self.fetch
        await withTaskGroup(of: (UUID, ResultValue).self) { group in
            for source in sources {
                group.addTask {
                    do { return (source.id, .sample(try await fetch(source.endpoint))) }
                    catch WindowsResourcesError.unsupportedVersion { return (source.id, .failure(.unsupported)) }
                    catch WindowsResourcesError.invalidSnapshot { return (source.id, .failure(.unsupported)) }
                    catch is DecodingError { return (source.id, .failure(.unsupported)) }
                    catch { return (source.id, .failure(.offline)) }
                }
            }
            for await (id, result) in group {
                guard token == generation, !Task.isCancelled else { group.cancelAll(); return }
                switch result {
                case .sample(let sample): readings[id] = CloudResourceReading(sample: sample)
                case .failure(let status):
                    readings[id] = CloudResourceReading(sample: readings[id]?.sample, failure: status)
                }
            }
        }
        if token == generation, !Task.isCancelled { publishWidgets(forceReload: false) }
    }

    private func publishWidgets(forceReload: Bool, rewriteUnchanged: Bool = false, now: Date = Date()) {
        guard let widgetSink else { return }
        let summaries = sources.map { source in
            let reading = readings[source.id] ?? CloudResourceReading()
            let sample = reading.sample
            if sample == nil, let cached = cachedCloudHosts[source.id] {
                let state: CloudWidgetHost.State
                switch reading.failure {
                case .offline: state = .offline
                case .unsupported: state = .unsupported
                default: state = cached.state(at: now)
                }
                return CloudWidgetHost(id: source.id, name: source.name, sampledAt: cached.sampledAt,
                                       cpu: cached.cpu, memory: cached.memory, disk: cached.disk,
                                       state: state, validUntil: cached.validUntil)
            }
            let state: CloudWidgetHost.State
            switch reading.status(at: now) {
            case .waiting: state = .waiting
            case .current: state = .current
            case .stale: state = .stale
            case .offline: state = .offline
            case .unsupported: state = .unsupported
            }
            let disks = sample?.disks.map { ratio($0.usedBytes, $0.totalBytes) } ?? []
            return CloudWidgetHost(id: source.id, name: source.name, sampledAt: sample?.generatedAt,
                                   cpu: sample?.cpu.usagePercent.map { Int($0.rounded()) },
                                   memory: sample.map { ratio($0.memory.usedBytes, $0.memory.totalBytes) },
                                   disk: disks.max(), state: state)
        }
        cachedCloudHosts = summaries.reduce(into: [:]) { $0[$1.id] = $1 }
        guard widgetSink.write(builtInHosts + summaries, rewriteUnchanged),
              forceReload || lastWidgetReload.map({ now.timeIntervalSince($0) >= 300 }) != false else { return }
        lastWidgetReload = now
        widgetSink.reload()
    }

    private func ratio(_ used: Int64, _ total: Int64) -> Int {
        Int((Double(used) / Double(total) * 100).rounded())
    }
}
