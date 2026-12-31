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
    var validUntil: Date?

    // These are stable roles, not hostnames or pairing identifiers. The phone
    // clears the old readings on forget, rejection or replacement.
    static let macRole = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!
    static let serverRole = UUID(uuidString: "00000000-0000-4000-8000-000000000002")!
    var isBuiltIn: Bool { id == Self.macRole || id == Self.serverRole }

    static func percentage(_ value: Double?) -> Int? {
        guard let value, value.isFinite, value >= 0 else { return nil }
        return Int(min(value, 100).rounded())
    }

    static let staleAfter: TimeInterval = 180

    var freshnessDeadline: Date? {
        guard state == .current else { return nil }
        return validUntil ?? sampledAt?.addingTimeInterval(Self.staleAfter)
    }

    func state(at date: Date) -> State {
        guard state == .current else { return state }
        return freshnessDeadline.map { date >= $0 ? .stale : .current } ?? .stale
    }
}

enum CloudWidgetCache {
    static let singleKind = "CloudResourceSingleWidget"
    static let groupKind = "CloudResourceGroupWidget"
    // macOS grants a sandboxed extension its group container without asking only
    // when the ID starts with the signing team ID, or a provisioning profile
    // authorises it. The Developer ID build embeds no profile (HH-160), so the
    // Mac widgets use the team-prefixed group. iOS keeps the registered group.
    #if os(macOS)
    static let suite = "CC8UTF7ATG.com.simplewithus.hoghunter"
    #else
    static let suite = "group.com.simplewithus.hoghunter"
    #endif
    static let key = "cloudResourceSummaries.v1"
    static let link = URL(string: "hoghunter://open/cloud-resources")!

    static func read() -> [CloudWidgetHost] {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suite) != nil,
              let data = UserDefaults(suiteName: suite)?.data(forKey: key), data.count <= 16 * 1024,
              let hosts = try? JSONDecoder().decode([CloudWidgetHost].self, from: data) else { return [] }
        return hosts
    }

    static func write(_ hosts: [CloudWidgetHost], force: Bool = false) -> Bool {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: suite) != nil,
              let defaults = UserDefaults(suiteName: suite) else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        guard let data = try? encoder.encode(hosts), data.count <= 16 * 1024 else { return false }
        guard force || defaults.data(forKey: key) != data else { return false }
        defaults.set(data, forKey: key)
        return true
    }
}
