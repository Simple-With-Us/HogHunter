import AppKit
import SwiftUI
import XCTest

@testable import HogHunter

/// Server status stays available from the quick view and the dashboard host scope.
@MainActor
final class PanelServerStatusTests: XCTestCase {

    private func sampleSnapshot() throws -> VPSStatusSnapshot {
        let json = """
        {
          "generated_at": "2026-10-18T19:15:03Z",
          "host": "fleet-hetzner-nbg1",
          "devices": {"root": {"mount": "/", "free_bytes": 74097487872, "note": "301GB disk: OS"}},
          "cpu": {"pct": 24.8, "load1": 3.07, "cores": 16},
          "memory": {"total_bytes": 32853925888, "used_bytes": 9095159808, "available_bytes": 23758766080}
        }
        """.data(using: .utf8)!
        return try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
    }

    /// A store whose server readings are already in hand, so nothing is
    /// fetched: the SSH fetcher refuses to run under a test.
    private func store(withSnapshot snapshot: VPSStatusSnapshot?) -> MaintainStore {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter-panel-server-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        return MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { _ in
                XCTFail("a test must not launch the script")
                return true
            },
            vpsFetcher: { _ in
                guard let snapshot else {
                    throw NSError(domain: "test", code: 1, userInfo: nil)
                }
                return snapshot
            }
        )
    }

    // MARK: - Navigation

    func testDashboardHasSeparateWindowsAndCloudResourcesWithOverviewFirst() {
        XCTAssertEqual(PanelTab.allCases.map(\.rawValue),
                       ["Overview", "Activity", "Storage", "Maintenance", "Network", "Windows Resources", "Cloud Resources"])
        XCTAssertFalse(PanelTab.hostSections.contains(.windowsResources))
        XCTAssertFalse(PanelTab.hostSections.contains(.cloudResources))
    }

    func testDashboardStartsWiderThanQuickView() {
        XCTAssertGreaterThan(HogHunterPanel.dashboardWidth, HogHunterPanel.panelWidth)
        XCTAssertGreaterThan(HogHunterPanel.dashboardHeight, HogHunterPanel.panelHeight)
    }

    // MARK: - The strip

    /// The strip sits on the Activity tab, so it has to fit the panel's inner
    /// width without pushing the list off the edge.
    func testTheServerStripFitsThePanelWidth() throws {
        let snapshot = try sampleSnapshot()
        let maintain = store(withSnapshot: snapshot)
        maintain.vpsStore.setHost("fleet-hetzner-nbg1")

        let host = NSHostingView(
            rootView: VPSStatusStripView(store: maintain.vpsStore, onOpen: {})
                .frame(width: HogHunterPanel.contentWidth, alignment: .leading)
        )
        XCTAssertLessThanOrEqual(host.fittingSize.width, HogHunterPanel.contentWidth + 1)
    }

    /// The strip is a button, and what it says is spoken: a person using a
    /// screen reader hears the server's state without reading a row of
    /// percentages off the screen.
    func testTheStripNamesTheHostAndItsReadings() throws {
        let snapshot = try sampleSnapshot()
        let label = VPSStatusStripView.stripLabel(snapshot: snapshot)
        XCTAssertTrue(label.contains("fleet-hetzner-nbg1"), label)
        XCTAssertTrue(label.contains("25%"), label)
        XCTAssertTrue(label.contains("28%"), label)
        XCTAssertTrue(label.contains("77% used"), label)
    }

    /// With nothing to report the label says so, rather than naming a host
    /// that is not there.
    func testTheStripLabelWithoutASnapshot() {
        XCTAssertEqual(VPSStatusStripView.stripLabel(snapshot: nil), "Remote server status")
    }

    /// The strip's label replaces its children's text for a screen reader,
    /// so the stale state the marker shows has to be spoken in the label.
    func testTheStripLabelSpeaksStaleness() throws {
        let snapshot = try sampleSnapshot()
        let label = VPSStatusStripView.stripLabel(snapshot: snapshot, isStale: true)
        XCTAssertTrue(label.contains("stale"), label)
        XCTAssertTrue(label.contains("read "), label)
    }

    // MARK: - What it looks like

    /// Draws the panel with a server to look at.  Set `HOGHUNTER_RENDER_DIR`
    /// to a folder, or create `/tmp/hoghunter-render`, and the pictures land
    /// there; without either the test draws nothing and only checks that
    /// something was drawn.
    func testRenderThePanelWithAServer() async throws {
        let snapshot = try sampleSnapshot()
        let maintain = store(withSnapshot: snapshot)
        maintain.vpsStore.setHost("fleet-hetzner-nbg1")
        maintain.vpsStore.fetch(force: true)
        // The read runs on its own task, and a busy CI machine can need longer than any one fixed pause.
        for _ in 0..<500 where maintain.vpsStore.isLoading {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(maintain.vpsStore.snapshot, "the stub fetcher must have answered")

        let size = CGSize(width: HogHunterPanel.panelWidth, height: HogHunterPanel.panelHeight)
        let panel = bitmap(of: VPSStatusStripView(store: maintain.vpsStore, onOpen: {})
            .frame(width: size.width - 28, height: 40, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: size.width, height: 40))
        XCTAssertNotNil(panel)
        try savePNG(panel, named: "server-strip")

        let tab = bitmap(of: ServerStatusView(store: maintain.vpsStore)
            .frame(width: size.width - 28, height: 520, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)), size: CGSize(width: size.width - 28, height: 520))
        XCTAssertNotNil(tab)
        try savePNG(tab, named: "server-tab")

        // The whole panel, as the menu bar shows it, with the strip in place.
        let hogStore = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("panel-server-\(UUID().uuidString).sqlite"),
            maintain: maintain
        )
        // Two samples so the Mac's graphs and rows have something to draw.
        _ = hogStore.tick()
        try await Task.sleep(nanoseconds: 1_200_000_000)
        _ = hogStore.tick()
        try await Task.sleep(nanoseconds: 600_000_000)
        let wholePanel = bitmap(of: HogHunterPanel(isQuickView: true).environmentObject(hogStore)
            .frame(width: size.width, height: size.height)
            .background(Color(nsColor: .windowBackgroundColor)), size: size)
        XCTAssertNotNil(wholePanel)
        try savePNG(wholePanel, named: "panel-with-server-strip")
        // The glance view is two columns wide: Mac on the left half, server on the right.
        XCTAssertGreaterThanOrEqual(HogHunterPanel.panelWidth, 700)
    }

    func testRenderServerActivityWithMeasuredAndProtectedProcesses() async throws {
        let base = try sampleSnapshot()
        let snapshot = VPSStatusSnapshot(
            generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: "Example Server",
            devices: base.devices,
            cpu: base.cpu,
            memory: base.memory,
            processes: [
                VPSProcess(pid: 27, name: "Transcoder", startTime: 110, owner: "app", container: "Media",
                           cpuPercent: 136, memoryBytes: 200_000_000, bootID: "fixture",
                           allowedActions: ["quit", "tame", "sample"]),
                VPSProcess(pid: 38, name: "Search Index", startTime: 220, owner: "app", container: "Search",
                           cpuPercent: 31, memoryBytes: 9_000_000_000, bootID: "fixture",
                           allowedActions: ["quit", "tame", "sample"]),
                VPSProcess(pid: 18, name: "Host Supervisor", startTime: 90, owner: "root", container: nil,
                           cpuPercent: 7, memoryBytes: nil, bootID: "fixture",
                           allowedActions: [], protectionReason: "Host infrastructure")
            ],
            // The workload rows are the look every row's menu copies, so the
            // picture has to show them beside the process rows: one that can
            // be acted on, and one that is protected.
            coolify: [
                VPSCoolifyResource(uuid: "fixture-search", name: "Search Service", container: "search-fixture",
                                   type: "application", status: "running", cpuPercent: 489,
                                   memoryBytes: 2_400_000_000, image: nil, startedAt: "2026-12-01T10:00:00Z",
                                   containerID: String(repeating: "ab", count: 32),
                                   allowedActions: ["stop", "restart"]),
                VPSCoolifyResource(uuid: "fixture-proxy", name: "Proxy", container: "proxy-fixture",
                                   type: "service", status: "running", cpuPercent: nil,
                                   memoryBytes: nil, image: nil, startedAt: "2026-12-01T10:00:00Z",
                                   containerID: String(repeating: "cd", count: 32),
                                   allowedActions: [], protectionReason: "Host infrastructure")
            ]
        )
        XCTAssertTrue(try XCTUnwrap(snapshot.coolify?.first).can(action: "stop"),
                      "the reference workload menu must be usable, or the picture proves nothing")
        let maintain = store(withSnapshot: snapshot)
        maintain.vpsStore.setHost("fixture")
        maintain.vpsStore.fetch(force: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(maintain.vpsStore.snapshot?.processes?.count, 3)
        XCTAssertEqual(maintain.vpsStore.snapshot?.coolify?.count, 2)

        // The 860-point dashboard leaves about 646 points after the sidebar and content padding.
        let size = CGSize(width: 646, height: 560)
        let activity = VPSResourceCardView(store: maintain.vpsStore, section: .activity)
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor))
        let image = try XCTUnwrap(bitmap(of: activity, size: size))
        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(size.width))
        try savePNG(image, named: "hh240-server-activity")
    }

    /// The Mac's dashboard Activity rows, drawn from hand-built rows so the
    /// picture always holds each kind: an ordinary process, a protected one
    /// (lock beside the name, menu still usable), a tamed one, and a history
    /// row with no live process.  Each ends in the same circled-ellipsis menu
    /// as the server's rows, and none carries a separate Quit button.
    func testRenderMacActivityRows() throws {
        let suite = "hh252-mac-activity-rows-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let hogStore = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("hh252-mac-rows-\(UUID().uuidString).sqlite"),
            defaults: preferences,
            maintain: store(withSnapshot: nil),
            startImmediately: false
        )
        XCTAssertFalse(hogStore.tick(), "the render must never start the real sampler")

        // This runner's own key: a live process the rows can name without
        // touching anything else.  Nothing here runs an action.
        let me = getpid()
        let liveKey = ProcessKey(pid: me, startTime: ProcessControl.startTime(me) ?? 1)
        func row(_ id: String, _ name: String, detail: String, cpu: Double, memory: UInt64,
                 keys: [ProcessKey], canQuit: Bool, blocked: String? = nil,
                 isTamed: Bool = false, canTame: Bool = false) -> HogRow {
            HogRow(id: id, keys: keys, name: name, detail: detail, cpuPercent: cpu, memoryBytes: memory,
                   peakMemoryBytes: nil, presence: nil, icon: nil, path: nil, isApp: false, isGroup: false,
                   canQuit: canQuit, quitBlockReason: blocked, isTamed: isTamed, canTame: canTame)
        }
        let rows = [
            row("p-fixture-1", "Code Editor", detail: "Developer tool", cpu: 122, memory: 4_800_000_000,
                keys: [liveKey], canQuit: true, canTame: true),
            row("p-fixture-2", "WindowServer", detail: "System process", cpu: 38, memory: 1_200_000_000,
                keys: [liveKey], canQuit: false, blocked: "system process"),
            row("p-fixture-3", "Backup Helper", detail: "Background helper", cpu: 15, memory: 900_000_000,
                keys: [liveKey], canQuit: true, isTamed: true, canTame: true),
            row("h-fixture-4", "Video Call", detail: "Seen earlier this hour", cpu: 24, memory: 1_500_000_000,
                keys: [], canQuit: false)
        ]

        let size = CGSize(width: 646, height: 220)
        let list = VStack(spacing: 4) {
            ForEach(rows) { row in
                HogRowView(row: row, scale: .perCore, coreCount: 12, store: hogStore)
            }
        }
        .padding(8)
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
        .defaultAppStorage(preferences)
        let image = try XCTUnwrap(bitmap(of: list, size: size))
        XCTAssertGreaterThanOrEqual(image.pixelsWide, Int(size.width))
        try savePNG(image, named: "hh252-mac-activity-rows")
    }

    private func bitmap<V: View>(of view: V, size: CGSize) -> NSBitmapImageRep? {
        let host = NSHostingView(rootView: view)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return nil }
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        return rep
    }

    private func savePNG(_ rep: NSBitmapImageRep?, named name: String) throws {
        guard let folder = Self.renderFolder else { return }
        let rep = try XCTUnwrap(rep, "nothing rendered for \(name)")
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        try data.write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }

    /// Where the pictures land.  The environment variable is the way the
    /// existing render tests take it, but it does not always reach the test
    /// host, so an existing directory asks for the pictures too.
    private static var renderFolder: String? {
        if let folder = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"], !folder.isEmpty {
            return folder
        }
        let folder = "/tmp/hoghunter-render"
        return FileManager.default.fileExists(atPath: folder) ? folder : nil
    }
}
