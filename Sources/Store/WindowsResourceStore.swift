import Combine
import Foundation

/// The Dashboard page and floating panel share one snapshot and one poller.
@MainActor
final class WindowsResourceStore: ObservableObject {
    static let shared = WindowsResourceStore()
    static let endpointKey = "windowsResourceEndpoint"
    static let displayNameKey = "windowsResourceDisplayName"

    @Published private(set) var endpoint: URL?
    @Published private(set) var displayName: String?
    @Published private(set) var snapshot: WindowsResourceSnapshot?
    @Published private(set) var error: String?
    @Published private(set) var isLoading = false

    private let defaults: UserDefaults
    private let fetch: (URL) async throws -> WindowsResourceSnapshot
    private var consumers: Set<UUID> = []
    private var poll: Task<Void, Never>?
    private var generation = UUID()

    init(defaults: UserDefaults = .standard, fetch: @escaping (URL) async throws -> WindowsResourceSnapshot = WindowsResourceClient.fetch(endpoint:)) {
        self.defaults = defaults
        self.fetch = fetch
        endpoint = defaults.string(forKey: Self.endpointKey).flatMap { try? WindowsResourceEndpoint.parse($0) }
        displayName = defaults.string(forKey: Self.displayNameKey).flatMap(Self.cleanedDisplayName)
    }

    private static func cleanedDisplayName(_ raw: String) -> String? {
        let value = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return value.isEmpty ? nil : value
    }

    func setDisplayName(_ raw: String) {
        let next = Self.cleanedDisplayName(raw)
        guard next != displayName else { return }
        if let next { defaults.set(next, forKey: Self.displayNameKey) }
        else { defaults.removeObject(forKey: Self.displayNameKey) }
        displayName = next
    }

    func configure(_ raw: String) throws {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let next = trimmed.isEmpty ? nil : try WindowsResourceEndpoint.parse(trimmed)
        guard next != endpoint else { return }
        if let next { defaults.set(next.absoluteString, forKey: Self.endpointKey) }
        else { defaults.removeObject(forKey: Self.endpointKey) }
        endpoint = next
        snapshot = nil
        error = nil
        restartPolling()
    }

    func start(for id: UUID) {
        let wasEmpty = consumers.isEmpty
        consumers.insert(id)
        if wasEmpty { restartPolling() }
    }

    func stop(for id: UUID) {
        if consumers.remove(id) != nil, consumers.isEmpty { restartPolling() }
    }

    func readNow() {
        if !isLoading { restartPolling() }
    }

    private func restartPolling() {
        poll?.cancel()
        poll = nil
        generation = UUID()
        isLoading = false
        guard !consumers.isEmpty, let endpoint else { return }
        let generation = self.generation
        poll = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh(endpoint, generation: generation)
                do { try await Task.sleep(for: .seconds(60)) }
                catch { break }
            }
        }
    }

    private func refresh(_ endpoint: URL, generation: UUID) async {
        guard generation == self.generation, !Task.isCancelled else { return }
        isLoading = true
        defer {
            if generation == self.generation { isLoading = false }
        }
        do {
            let next = try await fetch(endpoint)
            guard generation == self.generation, !Task.isCancelled else { return }
            snapshot = next
            error = nil
        } catch {
            guard generation == self.generation, !Task.isCancelled else { return }
            self.error = (error as? WindowsResourcesError)?.errorDescription
                ?? WindowsResourcesError.unavailable.errorDescription
        }
    }
}
