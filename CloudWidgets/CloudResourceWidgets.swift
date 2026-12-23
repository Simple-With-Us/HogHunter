import AppIntents
import SwiftUI
import WidgetKit

struct CloudWidgetDevice: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Host" }
    static var defaultQuery: CloudWidgetDeviceQuery { CloudWidgetDeviceQuery() }

    let id: String
    let name: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)") }
}

struct CloudWidgetDeviceQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [CloudWidgetDevice] {
        let configured = CloudWidgetCache.read()
        return identifiers.compactMap { id in
            configured.first { $0.id.uuidString == id }.map { CloudWidgetDevice(id: id, name: $0.name) }
        }
    }

    func suggestedEntities() async throws -> [CloudWidgetDevice] {
        CloudWidgetCache.read().map { CloudWidgetDevice(id: $0.id.uuidString, name: $0.name) }
    }
}

struct SelectCloudHost: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Host" }
    @Parameter(title: "Device") var device: CloudWidgetDevice?
}

enum CloudGroupMode: String, AppEnum {
    case all, selected
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Devices" }
    static var caseDisplayRepresentations: [CloudGroupMode: DisplayRepresentation] {
        [.all: "All Hosts", .selected: "Selected Hosts"]
    }
}

struct SelectCloudGroup: WidgetConfigurationIntent {
    static var title: LocalizedStringResource { "Hosts" }
    @Parameter(title: "Show", default: .all) var mode: CloudGroupMode
    @Parameter(title: "Selected Devices") var devices: [CloudWidgetDevice]?
}

struct CloudWidgetEntry: TimelineEntry {
    let date: Date
    let hosts: [CloudWidgetHost]
    let emptyTitle: String

    static func preview(_ date: Date, single: Bool, overflow: Bool = false) -> Self {
        func host(_ id: UUID, _ name: String, _ cpu: Int, _ memory: Int, _ disk: Int,
                  _ state: CloudWidgetHost.State = .current) -> CloudWidgetHost {
            CloudWidgetHost(id: id, name: name, sampledAt: date, cpu: cpu, memory: memory, disk: disk, state: state)
        }
        var devices = [host(CloudWidgetHost.macRole, "Mac", 20, 54, 63),
                       host(CloudWidgetHost.serverRole, "Server", 32, 44, 38, .stale),
                       host(UUID(), "Windows", 28, 61, 44), host(UUID(), "Linux", 12, 42, 66)]
        if overflow {
            devices += (5...8).map { host(UUID(), "Device \($0)", $0, 24, 30) }
        }
        return Self(date: date, hosts: single ? Array(devices.prefix(1)) : devices, emptyTitle: "No Hosts")
    }

    var timeline: Timeline<Self> {
        let deadlines = Set(hosts.compactMap { host -> Date? in
            guard let deadline = host.freshnessDeadline, deadline > date else { return nil }
            return deadline
        })
        let updates = deadlines.sorted().map { Self(date: $0, hosts: hosts, emptyTitle: emptyTitle) }
        return Timeline(entries: [self] + updates, policy: .after(date.addingTimeInterval(300)))
    }
}

struct CloudSingleProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CloudWidgetEntry { .preview(.now, single: true) }
    func snapshot(for configuration: SelectCloudHost, in context: Context) async -> CloudWidgetEntry {
        context.isPreview ? placeholder(in: context) : entry(configuration)
    }
    func timeline(for configuration: SelectCloudHost, in context: Context) async -> Timeline<CloudWidgetEntry> {
        entry(configuration).timeline
    }
    private func entry(_ configuration: SelectCloudHost) -> CloudWidgetEntry {
        let hosts = CloudWidgetCache.read()
        guard let selected = configuration.device else {
            return CloudWidgetEntry(date: .now, hosts: [], emptyTitle: hosts.isEmpty ? "No Hosts" : "Choose a Host")
        }
        return CloudWidgetEntry(date: .now, hosts: hosts.filter { $0.id.uuidString == selected.id }, emptyTitle: "Host Not Found")
    }
}

struct CloudGroupProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> CloudWidgetEntry { .preview(.now, single: false) }
    func snapshot(for configuration: SelectCloudGroup, in context: Context) async -> CloudWidgetEntry {
        context.isPreview ? placeholder(in: context) : entry(configuration)
    }
    func timeline(for configuration: SelectCloudGroup, in context: Context) async -> Timeline<CloudWidgetEntry> {
        entry(configuration).timeline
    }
    private func entry(_ configuration: SelectCloudGroup) -> CloudWidgetEntry {
        let hosts = CloudWidgetCache.read()
        if configuration.mode == .selected {
            let selected = Set((configuration.devices ?? []).map(\.id))
            return CloudWidgetEntry(date: .now, hosts: hosts.filter { selected.contains($0.id.uuidString) },
                                    emptyTitle: selected.isEmpty ? "Choose Hosts" : "Hosts Not Found")
        }
        return CloudWidgetEntry(date: .now, hosts: hosts, emptyTitle: "No Hosts")
    }
}

struct CloudSingleWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: CloudWidgetCache.singleKind, intent: SelectCloudHost.self,
                               provider: CloudSingleProvider()) { entry in
            CloudResourceWidgetView(entry: entry, single: true)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Host")
        .description("See the last reading from one Mac, server, or cloud machine.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct CloudGroupWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: CloudWidgetCache.groupKind, intent: SelectCloudGroup.self,
                               provider: CloudGroupProvider()) { entry in
            CloudResourceWidgetView(entry: entry, single: false)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Hosts")
        .description("See the last readings for all or selected hosts that fit. Tap for the full list.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

struct CloudResourceWidgetView: View {
    @Environment(\.widgetFamily) private var actualFamily
    let entry: CloudWidgetEntry
    let single: Bool
    var previewFamily: WidgetFamily?

    private var family: WidgetFamily { previewFamily ?? actualFamily }
    private var capacity: Int { single ? 1 : family == .systemLarge ? 6 : 2 }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if entry.hosts.isEmpty {
                Label(entry.emptyTitle, systemImage: "server.rack")
                    .font(.headline)
                Text("Open Hog Hunter for the full host list.").font(.caption).foregroundStyle(.secondary)
            } else {
                if !single {
                    Label("Hosts", systemImage: "server.rack").font(.caption.weight(.semibold))
                }
                ForEach(entry.hosts.prefix(capacity)) { host in
                    if single { singleHost(host) } else { groupRow(host) }
                }
                if entry.hosts.count > capacity {
                    Text("\(capacity) of \(entry.hosts.count) shown · Tap for all").font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .widgetURL(CloudWidgetCache.link)
        .privacySensitive()
    }

    private func singleHost(_ host: CloudWidgetHost) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(host.name).font(.headline).lineLimit(1)
            freshness(host)
            if family == .systemSmall {
                VStack(alignment: .leading, spacing: 4) {
                    Text("CPU \(percent(host.cpu))")
                    Text("RAM \(percent(host.memory))")
                }
                .font(.caption.weight(.semibold)).monospacedDigit()
            } else {
                HStack(spacing: 18) {
                    metric("CPU", host.cpu)
                    metric("Memory", host.memory)
                    metric("Fullest Disk", host.disk)
                }
            }
        }
    }

    private func groupRow(_ host: CloudWidgetHost) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(host.name).font(.subheadline.weight(.semibold)).lineLimit(1)
                freshness(host)
            }
            Spacer(minLength: 0)
            Text("CPU \(percent(host.cpu))").lineLimit(1)
            Text("RAM \(percent(host.memory))").lineLimit(1)
        }
        .font(.caption2).monospacedDigit()
    }

    private func freshness(_ host: CloudWidgetHost) -> some View {
        HStack(spacing: 3) {
            Text(host.state(at: entry.date).label)
            if let sample = host.sampledAt {
                Text("·")
                Text(sample, style: .relative)
            }
        }
        .font(.caption2).lineLimit(1).foregroundStyle(.secondary)
    }

    private func metric(_ title: String, _ value: Int?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(percent(value)).font(.title3.weight(.semibold)).monospacedDigit()
            Text(title).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func percent(_ value: Int?) -> String { value.map { "\($0)%" } ?? "–" }
}
