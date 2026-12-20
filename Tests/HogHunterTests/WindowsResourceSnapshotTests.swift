import Foundation
import XCTest
@testable import HogHunter

final class WindowsResourceSnapshotTests: XCTestCase {
    static let fixture = """
    {
      "schema_version": 1,
      "generated_at": "2026-12-20T00:00:00Z",
      "host": "WINDOWS-WORKER",
      "os": "Microsoft Windows Server 2022 Datacenter",
      "cpu": {"model": "AMD EPYC 7R13", "logical_processors": 64, "usage_percent": 37},
      "memory": {"total_bytes": 549755813888, "available_bytes": 343597383680},
      "disks": [{"drive": "C:", "total_bytes": 1073741824000, "free_bytes": 601295421440}],
      "gpus": [{"index": 0, "name": "NVIDIA L40S", "usage_percent": 72,
                "memory_used_bytes": 19327352832, "memory_total_bytes": 48318382080,
                "temperature_celsius": 62, "power_watts": 173.4}]
    }
    """
    static let fixtureDate = Date(timeIntervalSince1970: 1_797_724_800)

    func testDecodesTheWindowsWireFormat() throws {
        let sample = try decode(Self.fixture)
        XCTAssertEqual(sample.generatedAt, Self.fixtureDate)
        XCTAssertEqual(sample.cpu.logicalProcessors, 64)
        XCTAssertEqual(sample.memory.usedBytes, 206_158_430_208)
        XCTAssertEqual(sample.disks.first?.drive, "C:")
        XCTAssertEqual(sample.gpus.first?.name, "NVIDIA L40S")
        XCTAssertEqual(sample.gpus.first?.memoryUsedBytes, 19_327_352_832)
        XCTAssertEqual(sample.gpus.first?.temperatureCelsius, 62)
        XCTAssertEqual(sample.gpus.first?.powerWatts, 173.4)
        XCTAssertFalse(sample.isStale(at: sample.generatedAt.addingTimeInterval(179)))
        XCTAssertTrue(sample.isStale(at: sample.generatedAt.addingTimeInterval(180)))
    }

    func testDistinguishesZeroFromUnavailableAndAllowsNoGPU() throws {
        let withoutCounters = Self.fixture
            .replacingOccurrences(of: #""usage_percent": 72"#, with: #""usage_percent": 0"#)
            .replacingOccurrences(of: #""power_watts": 173.4"#, with: #""power_watts": null"#)
        XCTAssertEqual(try decode(withoutCounters).gpus.first?.usagePercent, 0)
        XCTAssertNil(try decode(withoutCounters).gpus.first?.powerWatts)
        let noGPU = Self.fixture.components(separatedBy: #""gpus": ["#)[0] + #""gpus": []}"#
        XCTAssertTrue(try decode(noGPU).gpus.isEmpty)
    }

    func testRejectsUnsupportedVersionImpossibleReadingsAndFutureClock() {
        for (before, after) in [(#""schema_version": 1"#, #""schema_version": 2"#),
                                ("available_bytes\": 343597383680", "available_bytes\": 549755813889"),
                                ("power_watts\": 173.4", "power_watts\": -1"),
                                ("2026-12-20T00:00:00Z", "2026-12-20T00:01:01Z")] {
            XCTAssertThrowsError(try decode(Self.fixture.replacingOccurrences(of: before, with: after)), after)
        }
        XCTAssertThrowsError(try WindowsResourceSnapshot.decode(Data(repeating: 32, count: 65_537)))
    }

    func testValidatesOnlyTailnetHTTPSFileEndpoints() throws {
        let host = "windows.tailnet.ts.net:10443"
        let path = WindowsResourceEndpoint.snapshotPath
        let good = "https://\(host)\(path)"
        XCTAssertEqual(try WindowsResourceEndpoint.parse(" \(good)\n").absoluteString, good)
        for bad in ["http://\(host)\(path)", "https://\(host)", "https://\(host)/another.json",
                    "https://\(host)\(path)?token=test", "https://\(host)\(path)#page",
                    "https://user@\(host)\(path)", "https://windows.tailnet.ts.net.invalid\(path)",
                    "https://127.0.0.1\(path)", "https://windows.tailnet.ts.net:0\(path)",
                    "https://windows.tailnet%2Ets.net\(path)"] {
            XCTAssertThrowsError(try WindowsResourceEndpoint.parse(bad), bad)
        }
    }

    private func decode(_ value: String) throws -> WindowsResourceSnapshot {
        try WindowsResourceSnapshot.decode(Data(value.utf8), now: Self.fixtureDate)
    }
}
