import Foundation

enum CloudResourcePlatform: String, Codable, CaseIterable, Sendable {
    case windows = "Windows"
    case linux = "Linux"
}

/// A device's stable identity belongs to its registration, not its hostname.
/// The endpoint stays in app-local settings, never in a widget summary.
struct CloudResourceSource: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let name: String
    let platform: CloudResourcePlatform
    let endpoint: URL

    static let limit = 12

    init(id: UUID = UUID(), name: String, platform: CloudResourcePlatform, endpoint: String) throws {
        let label = name.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !label.isEmpty, label.utf8.count <= 80,
              !label.contains("://"), !label.lowercased().contains(".ts.net"),
              label.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw CloudResourceSetupError.invalidName
        }
        self.id = id
        self.name = label
        self.platform = platform
        self.endpoint = try WindowsResourceEndpoint.parse(endpoint)
    }

    /// Same resource regardless of HTTPS case or explicit default port.
    var endpointID: String {
        var parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        parts?.scheme = "https"
        let host = parts?.host?.lowercased()
        parts?.host = host
        if parts?.port == 443 { parts?.port = nil }
        return parts?.string ?? endpoint.absoluteString
    }

    static func read(_ data: Data?) -> [Self] {
        guard let data, data.count <= 64 * 1024,
              let records = try? JSONDecoder().decode([Self].self, from: data) else { return [] }
        var ids: Set<UUID> = []
        var endpoints: Set<String> = []
        return records.prefix(limit).compactMap { record in
            guard let source = try? Self(id: record.id, name: record.name, platform: record.platform,
                                         endpoint: record.endpoint.absoluteString),
                  !ids.contains(source.id), !endpoints.contains(source.endpointID) else { return nil }
            ids.insert(source.id)
            endpoints.insert(source.endpointID)
            return source
        }
    }
}

enum CloudResourceSetupError: LocalizedError {
    case invalidName, duplicate, limit

    var errorDescription: String? {
        switch self {
        case .invalidName: return "Enter a short display name, not an address."
        case .duplicate: return "That snapshot source is already configured."
        case .limit: return "Remove a source before adding another."
        }
    }
}

struct CloudResourceReading: Equatable {
    enum Status: String, Equatable, Sendable {
        case waiting = "Waiting for Reading"
        case current = "Current"
        case stale = "Stale"
        case offline = "Unavailable"
        case unsupported = "Unsupported Snapshot"
    }

    var sample: WindowsResourceSnapshot?
    var failure: Status?

    func status(at now: Date) -> Status {
        if let failure { return failure }
        guard let sample else { return .waiting }
        return sample.isStale(at: now) ? .stale : .current
    }
}
