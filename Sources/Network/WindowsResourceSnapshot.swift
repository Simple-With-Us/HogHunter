import Foundation

struct WindowsResourceSnapshot: Decodable, Equatable, Sendable {
    struct CPU: Decodable, Equatable, Sendable {
        let model: String
        let logicalProcessors: Int
        let usagePercent: Double?
    }

    struct Memory: Decodable, Equatable, Sendable {
        let totalBytes: Int64
        let availableBytes: Int64
        var usedBytes: Int64 { totalBytes - availableBytes }
    }

    struct Disk: Decodable, Equatable, Sendable, Identifiable {
        let drive: String
        let totalBytes: Int64
        let freeBytes: Int64
        var id: String { drive }
        var usedBytes: Int64 { totalBytes - freeBytes }
    }

    struct GPU: Decodable, Equatable, Sendable, Identifiable {
        let index: Int
        let name: String
        let usagePercent: Double?
        let memoryUsedBytes: Int64?
        let memoryTotalBytes: Int64?
        let temperatureCelsius: Double?
        let powerWatts: Double?
        var id: Int { index }
    }

    let schemaVersion: Int
    let generatedAt: Date
    let host: String
    let os: String
    let cpu: CPU
    let memory: Memory
    let disks: [Disk]
    let gpus: [GPU]

    static let staleAfter: TimeInterval = 180
    static let maximumPayloadBytes = 64 * 1024

    func isStale(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(generatedAt) >= Self.staleAfter
    }

    static func decode(_ data: Data, now: Date = Date()) throws -> Self {
        guard data.count <= maximumPayloadBytes else { throw WindowsResourcesError.invalidSnapshot }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        let sample = try decoder.decode(Self.self, from: data)
        guard sample.schemaVersion == 1 else { throw WindowsResourcesError.unsupportedVersion }
        guard sample.generatedAt.timeIntervalSince(now) <= 60,
              isLabel(sample.host), isLabel(sample.os), isLabel(sample.cpu.model), sample.cpu.logicalProcessors > 0,
              isPercent(sample.cpu.usagePercent),
              isCapacity(total: sample.memory.totalBytes, available: sample.memory.availableBytes),
              sample.disks.count <= 26, Set(sample.disks.map(\.drive)).count == sample.disks.count,
              sample.disks.allSatisfy({ isLabel($0.drive) && isCapacity(total: $0.totalBytes, available: $0.freeBytes) }),
              sample.gpus.count <= 32, Set(sample.gpus.map(\.index)).count == sample.gpus.count,
              sample.gpus.allSatisfy({ gpu in
                  gpu.index >= 0 && isLabel(gpu.name) && isPercent(gpu.usagePercent)
                      && (gpu.temperatureCelsius.map { (0...250).contains($0) } ?? true)
                      && (gpu.powerWatts.map { $0.isFinite && $0 >= 0 } ?? true)
                      && (gpu.memoryTotalBytes.map { $0 > 0 } ?? true)
                      && (gpu.memoryUsedBytes.map { used in
                          gpu.memoryTotalBytes.map { (0...$0).contains(used) } ?? false
                      } ?? true)
              }) else { throw WindowsResourcesError.invalidSnapshot }
        return sample
    }

    private static func isLabel(_ value: String) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.utf8.count <= 256
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }

    private static func isPercent(_ value: Double?) -> Bool {
        value.map { (0...100).contains($0) } ?? true
    }

    private static func isCapacity(total: Int64, available: Int64) -> Bool {
        total > 0 && (0...total).contains(available)
    }
}

enum WindowsResourcesError: LocalizedError {
    case invalidEndpoint, unavailable, invalidSnapshot, unsupportedVersion

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint: return "Enter the HTTPS Snapshot URL from Tailscale Serve."
        case .unavailable: return "Can't Read the Snapshot. Check Tailscale and the Windows Collector."
        case .invalidSnapshot: return "Windows Returned an Invalid Snapshot."
        case .unsupportedVersion: return "This Snapshot Requires a Different Hog Hunter Version."
        }
    }
}

enum WindowsResourceEndpoint {
    static let snapshotPath = "/hoghunter/resources.json"

    static func parse(_ string: String) throws -> URL {
        let text = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 512, let parts = URLComponents(string: text),
              parts.scheme?.lowercased() == "https", let host = parts.percentEncodedHost?.lowercased(),
              host.utf8.count <= 253,
              host.range(of: #"^[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.ts\.net$"#,
                         options: .regularExpression) != nil,
              parts.user == nil, parts.password == nil, parts.fragment == nil, parts.query == nil,
              parts.percentEncodedPath == snapshotPath, parts.port.map({ (1...65535).contains($0) }) ?? true,
              let url = parts.url else { throw WindowsResourcesError.invalidEndpoint }
        return url
    }
}
