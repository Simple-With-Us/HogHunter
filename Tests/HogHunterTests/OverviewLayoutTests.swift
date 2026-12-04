import AppKit
import SwiftUI
import XCTest
@testable import HogHunter

@MainActor
final class OverviewLayoutTests: XCTestCase {

    private let minimumSize = CGSize(width: 860, height: 580)
    private let grownSize   = CGSize(width: 1050, height: 780)
    private let windowWidth: CGFloat = 1024
    private let windowHeight: CGFloat = 848

    /// A fixture the Overview can render without starting the sampler.
    private func populatedStore(_ preferences: UserDefaults,
                                processRows: [(String, Double, UInt64)]? = nil) -> HogStore {
        let store = HogStore(historyURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("overview-layout-\(UUID().uuidString).sqlite"),
            defaults: preferences, startImmediately: false)
        XCTAssertFalse(store.tick(), "the layout test host must never start the real sampler")
        var pulse = MachinePulse.empty
        pulse.cpuPercent = 68
        pulse.visibleCpuPercent = 61
        pulse.coreCount = 12
        pulse.readableProcessCount = 7
        pulse.memoryUsedBytes = 24_000_000_000
        pulse.appMemoryBytes = 15_000_000_000
        pulse.wiredBytes = 5_000_000_000
        pulse.compressedBytes = 4_000_000_000
        pulse.totalMemoryBytes = 32_000_000_000
        pulse.swapUsedBytes = 6_000_000_000
        pulse.swapTotalBytes = 12_000_000_000
        pulse.pressure = .warning
        pulse.thermalState = .serious
        pulse.batteryPercent = 67
        pulse.isCharging = false
        pulse.powerSource = "Battery Power"
        pulse.sampledAt = Date()

        let processRows: [(String, Double, UInt64)] = processRows ?? [
            ("Browser", 180, 7_400_000_000),
            ("Code Editor", 122, 4_800_000_000),
            ("Design Tool", 71, 3_200_000_000),
            ("Photo Library", 38, 2_100_000_000),
            ("Video Call", 24, 1_500_000_000),
            ("Backup Helper", 15, 900_000_000),
            ("Terminal", 6, 420_000_000),
        ]
        let processes = processRows.enumerated().map { index, row in
            let pid = pid_t(90_000 + index)
            return ProcessSample(key: ProcessKey(pid: pid, startTime: UInt64(index + 1)),
                ppid: 1, uid: getuid(), name: row.0, path: "/fixture/\(index)", cpuPercent: row.1,
                hasBaseline: true, footprintBytes: row.2, residentBytes: row.2, threadCount: 8,
                diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0, idleWakeupsPerSec: 0)
        }
        store.applyLayoutSnapshotForTest(Snapshot(pulse: pulse, processes: processes, hasBaseline: true),
            cpuHistory: (0..<30).map { Double(25 + ($0 * 13) % 55) },
            diskSpace: DiskSpace(freeBytes: 120_000_000_000, totalBytes: 500_000_000_000))
        return store
    }

    private func render<V: View>(_ host: NSHostingView<V>, size: CGSize, name: String) throws {
        let directory = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("overview-layout").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        // The host must lay out in a window and cache its display, or the
        // bitmap comes back black (the Maintain layout tests do the same).
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds),
            "nothing rendered for \(name)")
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }

    func testMacSortReranksBeforeTrimmingTheActivitySample() async throws {
        let suiteName = "hh-overview-sort-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let rows: [(String, Double, UInt64)] = (0..<32).map { index in
            let name = "Worker \(index)"
            let cpuPercent = Double(100 - index)
            let memoryBytes = UInt64(index + 1) * UInt64(100_000_000)
            return (name, cpuPercent, memoryBytes)
        }
        let store = populatedStore(suite, processRows: rows)
        XCTAssertEqual(store.rows.first?.name, "Worker 0")
        XCTAssertFalse(store.rows.contains { $0.name == "Worker 31" })

        store.sort = .memory
        for _ in 0..<100 where store.rows.first?.name != "Worker 31" {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(store.rows.first?.name, "Worker 31")
        XCTAssertFalse(store.rows.contains { $0.name == "Worker 0" })
    }

    /// The panel must fit within the height it is offered rather than asking
    /// for more than the window has.
    func testOverviewPanelDoesNotOverflowTheHeightItIsOffered() throws {
        let suiteName = "hh-overview-layout-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        let store = populatedStore(suite)
        let root = HogHunterPanel(initialTab: .overview)
            .environmentObject(store)
            .defaultAppStorage(suite)
            .frame(width: windowWidth, height: windowHeight)
        let host = NSHostingView(rootView: root)
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(origin: .zero, size: CGSize(width: windowWidth, height: windowHeight))
        host.layoutSubtreeIfNeeded()
        let fitted = host.fittingSize
        XCTAssertLessThanOrEqual(fitted.height, windowHeight + 1,
            "the overview panel wants \(Int(fitted.height))pt but was offered \(Int(windowHeight))pt")
    }

    /// The runner draws the Overview at minimum and grown sizes so the owner
    /// can see the result without launching the app on their machine.
    func testOverviewRendersForTheRunner() throws {
        let suiteName = "hh-overview-layout-\(UUID().uuidString)"
        let suite = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { suite.removePersistentDomain(forName: suiteName) }
        for (name, size) in [("hh236-overview-minimum", minimumSize),
                             ("hh236-overview-grown", grownSize)] {
            let store = populatedStore(suite)
            let root = HogHunterPanel(initialTab: .overview)
                .environmentObject(store)
                .defaultAppStorage(suite)
                .frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: root)
            host.appearance = NSAppearance(named: .aqua)
            host.frame = CGRect(origin: .zero, size: size)
            try render(host, size: size, name: name)
        }
    }
}
