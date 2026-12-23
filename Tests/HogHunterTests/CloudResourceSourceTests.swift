import Foundation
import XCTest
@testable import HogHunter

final class CloudResourceSourceTests: XCTestCase {
    func testDeviceIDSurvivesLocalStorageAndLabelEdit() throws {
        let initial = try source("  Test   Machine ", host: "first.tailnet.ts.net")
        let changed = try source("Renamed Device", host: "first.tailnet.ts.net", id: initial.id)
        let data = try JSONEncoder().encode([changed])
        XCTAssertEqual(initial.name, "Test Machine")
        XCTAssertEqual(CloudResourceSource.read(data).first?.id, initial.id)
        XCTAssertEqual(CloudResourceSource.read(data).first?.name, "Renamed Device")
    }

    func testRevalidatesLocalSettingsAndDropsDuplicateIdentifiersAndURLs() throws {
        let first = try source("Windows", host: "first.tailnet.ts.net")
        let sameID = try source("Linux", host: "second.tailnet.ts.net", id: first.id)
        let sameURL = try source("Other", host: "first.tailnet.ts.net")
        let data = try JSONEncoder().encode([first, sameID, sameURL])
        XCTAssertEqual(CloudResourceSource.read(data), [first])
        let poisoned = String(decoding: data, as: UTF8.self)
            .replacingOccurrences(of: "first.tailnet.ts.net", with: "example.invalid")
            .replacingOccurrences(of: "second.tailnet.ts.net", with: "example.invalid")
        XCTAssertEqual(CloudResourceSource.read(Data(poisoned.utf8)), [])
    }

    @MainActor
    func testExistingMacWindowsRegistrationImportsOnceWithoutChangingOriginal() throws {
        let suite = "hh.cloud.migration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let endpoint = "https://windows.fixture.ts.net/hoghunter/resources.json"
        defaults.set(endpoint, forKey: WindowsResourceStore.endpointKey)
        defaults.set("Laptop Renderer", forKey: WindowsResourceStore.displayNameKey)
        let first = CloudResourceStore(defaults: defaults)
        let registration = try XCTUnwrap(first.sources.first)
        XCTAssertEqual(registration.name, "Laptop Renderer")
        XCTAssertEqual(CloudResourceStore(defaults: defaults).sources.first?.id, registration.id)
        try first.remove(registration.id)
        XCTAssertTrue(CloudResourceStore(defaults: defaults).sources.isEmpty)
        XCTAssertEqual(defaults.string(forKey: WindowsResourceStore.endpointKey), endpoint)
    }

    func testLinuxWireReadAndSeparateFreshnessStates() throws {
        let raw = """
        {"schema_version":1,"generated_at":"2026-12-20T00:00:00Z","host":"Sample Linux",
         "os":"Linux","cpu":{"model":"Linux CPU","logical_processors":4,"usage_percent":0},
         "memory":{"total_bytes":2048,"available_bytes":1024},
         "disks":[{"drive":"Root","total_bytes":9000,"free_bytes":1000}],"gpus":[]}
        """
        let now = WindowsResourceSnapshotTests.fixtureDate
        let sample = try WindowsResourceSnapshot.decode(Data(raw.utf8), now: now)
        XCTAssertEqual(sample.cpu.usagePercent, 0)
        XCTAssertEqual(sample.disks.first?.usedBytes, 8000)
        XCTAssertTrue(sample.gpus.isEmpty)
        var reading = CloudResourceReading()
        XCTAssertEqual(reading.status(at: now), .waiting)
        reading.sample = sample
        XCTAssertEqual(reading.status(at: now), .current)
        XCTAssertEqual(reading.status(at: now.addingTimeInterval(180)), .stale)
        reading.failure = .offline
        XCTAssertEqual(reading.status(at: now), .offline)
        XCTAssertEqual(reading.sample, sample)
        reading.failure = .unsupported
        XCTAssertEqual(reading.status(at: now), .unsupported)
    }

    private func source(_ name: String, host: String, id: UUID = UUID()) throws -> CloudResourceSource {
        try CloudResourceSource(id: id, name: name, platform: .windows,
                                endpoint: "https://\(host)\(WindowsResourceEndpoint.snapshotPath)")
    }
}
