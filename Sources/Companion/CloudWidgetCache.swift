import Foundation

/// Widget storage is intentionally a smaller type than the app's readings.
struct CloudWidgetHost: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case waiting, current, stale, offline, unsupported

        var label: String {
            switch self {
            case .waiting: return "No Reading"
            case .current: return "Current"
            case .stale: return "Stale"
            case .offline: return "Unavailable"
            case .unsupported: return "Unsupported"
            }
        }
    }

    let id: UUID
    let name: String
    let sampledAt: Date?
    let cpu: Int?
    let memory: Int?
    let disk: Int?
    let state: State

    static let staleAfter: TimeInterval = 180

    func state(at date: Date) -> State {
        guard state == .current, let sampledAt else { return state }
        return date.timeIntervalSince(sampledAt) >= Self.staleAfter ? .stale : .current
    }
}

enum CloudWidgetCache {
    static let singleKind = "CloudResourceSingleWidget"
    static let groupKind = "CloudResourceGroupWidget"
    static let suite = "group.com.simplewithus.hoghunter"
    static let key = "cloudResourceSummaries.v1"
    static let link = URL(string: "hoghunter://open/cloud-resources")!

    static func read() -> [CloudWidgetHost] {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suite) != nil,
              let data = UserDefaults(suiteName: suite)?.data(forKey: key), data.count <= 16 * 1024,
              let hosts = try? JSONDecoder().decode([CloudWidgetHost].self, from: data) else { return [] }
        return hosts
    }

    static func write(_ hosts: [CloudWidgetHost]) -> Bool {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suite) != nil,
              let defaults = UserDefaults(suiteName: suite) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(hosts), data.count <= 16 * 1024 else { return false }
        guard defaults.data(forKey: key) != data else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
