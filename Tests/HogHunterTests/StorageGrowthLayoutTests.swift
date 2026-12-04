import AppKit
import Darwin
import SwiftUI
import XCTest
@testable import HogHunter

@MainActor
final class StorageGrowthLayoutTests: XCTestCase {
    func testMountedDrivePageStaysClampedAfterRemovalAndReplug() {
        var page = HogHunterPanel.clampedMountedDrivePage(2, count: 12)
        XCTAssertEqual(page, 2)
        page = HogHunterPanel.clampedMountedDrivePage(page, count: 3)
        XCTAssertEqual(page, 0)
        page = HogHunterPanel.clampedMountedDrivePage(page, count: 12)
        XCTAssertEqual(page, 0)
        XCTAssertEqual(HogHunterPanel.clampedMountedDrivePage(2, count: 0), 0)
        XCTAssertEqual(HogHunterPanel.clampedMountedDrivePage(-1, count: 12), 0)
        XCTAssertEqual(HogHunterPanel.clampedMountedDrivePage(2, count: 6), 1)
        XCTAssertEqual(HogHunterPanel.clampedMountedDrivePage(4, count: 12, pageSize: 3), 3)
        XCTAssertEqual(HogHunterPanel.clampedMountedDrivePage(3, count: 5, pageSize: 3), 1)
    }

    private var dashboardStageWidth: CGFloat { HogHunterPanel.dashboardWidth - 154 - 24 - 36 }

    func testCompactRowsAndServerContentRenderWithinPanelWidth() async throws {
        let now = Date()
        let snapshot = VPSStatusSnapshot(
            generatedAt: ISO8601DateFormatter().string(from: now), host: "Development Server",
            devices: ["root": VPSDevice(mount: "/", freeBytes: 70_000_000_000, note: "301GB disk")],
            appDbs: ["st_app_db": 19_756_849_561, "ct_db": 4_000_000_000, "um_db": 900_000_000],
            cpu: VPSCPU(pct: 48, load1: 4.8, cores: 16),
            memory: VPSMemory(totalBytes: 32_000_000_000, usedBytes: 20_000_000_000, availableBytes: 12_000_000_000),
            largestDirs: [VPSDirectory(path: "~/Code", bytes: 25_000_000_000),
                          VPSDirectory(path: "~/apps/lanes", bytes: 12_000_000_000),
                          VPSDirectory(path: "~/.codex", bytes: 5_000_000_000)],
            toolStatuses: [VPSToolStatus(id: "codex", name: "Codex", state: .running, count: 2),
                           VPSToolStatus(id: "shellular", name: "Shellular", state: .running, count: 1),
                           VPSToolStatus(id: "muse", name: "Muse", state: .stopped, count: 0)],
            databaseSamples: [VPSSizeSample(path: "st_app_db", bytes: 18_293_379_223,
                                           sampledAt: now.addingTimeInterval(-86_400).timeIntervalSince1970)]
        )
        let history = SizeGrowthHistory(fileURL: nil, now: { now })
        let store = VPSStatusStore(initialHost: "fixture", fetcher: { _ in snapshot }, history: history)
        store.fetch(force: true)
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.databasePercentChange(key: "st_app_db") ?? 0, 8, accuracy: 0.01)

        let width = dashboardStageWidth
        let view = ServerStatusView(store: store)
            .frame(width: width, alignment: .topLeading)
            .padding(8)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 17)
        try render(host, size: CGSize(width: width + 16, height: 650), name: "hh165-server")

        let row = NSHostingView(rootView: VStack(alignment: .leading, spacing: 8) {
            SizeUsageRow(name: "Socratic Trade", bytes: 19_756_849_561, percentChange: 8)
            SizeUsageRow(name: "~/apps/lanes", bytes: 12_000_000_000, percentChange: -12)
            SizeUsageRow(name: "~/.codex", bytes: 5_000_000_000, percentChange: 0.8)
            SizeUsageRow(name: "~/Code", bytes: 25_000_000_000, percentChange: 0.02)
        }.padding(10).frame(width: 320).background(Color(nsColor: .windowBackgroundColor)))
        row.appearance = NSAppearance(named: .aqua)
        try render(row, size: CGSize(width: 320, height: 110), name: "hh165-size-rows")
    }

    /// Measure the complete report at its natural height.  A fixed-height
    /// wrapper or clipping here would let an overflowing last row pass.
    func testFullServerReportFitsWithoutScrollingAtDefaultPanelSize() async throws {
        let now = Date()
        let paths = ["/var/lib/docker", "/var/lib/docker/volumes", "/data", "/data/backups",
                     "/root/Code", "/root/apps/lanes", "/root/.claude", "/root/.codex",
                     "/root/.config/muse", "/root/.minimax", "/root/.minimax-code",
                     "/root/.npm", "/root/.cache"]
        let toolNames = ["Claude Code", "Codex", "Muse", "MiniMax Code", "Fleet CLI", "Fleet Listener",
                         "Fleet Recall", "Shellular", "Docker", "PostgreSQL", "Redis"]
        let states: [VPSToolStatus.State] = [.running, .stopped, .absent, .unknown]
        let snapshot = VPSStatusSnapshot(
            generatedAt: ISO8601DateFormatter().string(from: now), host: "fleet-hetzner-nbg1",
            devices: ["root": VPSDevice(mount: "/", freeBytes: 74_097_487_872, note: "301GB disk: OS"),
                      "tmp": VPSDevice(mount: "/tmp", freeBytes: 16_201_887_744, note: "16GB RAM tmpfs"),
                      "shm": VPSDevice(mount: "/dev/shm", freeBytes: 16_424_865_792, note: "16GB RAM tmpfs")],
            appDbs: ["st_app_db": 19_904_122_112, "ct_db": 4_736_902_136, "um_db": 3_457_937_592],
            cpu: VPSCPU(pct: 24.8, load1: 3.07, cores: 16),
            memory: VPSMemory(totalBytes: 32_853_925_888, usedBytes: 9_095_159_808, availableBytes: 23_758_766_080),
            swap: VPSSwap(totalBytes: 18_253_602_816, usedBytes: 9_132_191_744, freeBytes: 9_121_411_072),
            largestDirs: paths.enumerated().map {
                VPSDirectory(path: $0.element, bytes: Int64(78_000_000_000 / ($0.offset + 1)))
            },
            toolStatuses: toolNames.enumerated().map {
                VPSToolStatus(id: $0.element, name: $0.element, state: states[$0.offset % states.count], count: 3)
            },
            databaseSamples: [VPSSizeSample(path: "st_app_db", bytes: 18_000_000_000,
                                           sampledAt: now.addingTimeInterval(-86_400).timeIntervalSince1970)],
            directorySamples: paths.map {
                VPSSizeSample(path: $0, bytes: 100_000_000_000,
                              sampledAt: now.addingTimeInterval(-86_400).timeIntervalSince1970)
            }
        )
        let store = VPSStatusStore(initialHost: "fixture", fetcher: { _ in snapshot },
                                   history: SizeGrowthHistory(fileURL: nil, now: { now }))
        store.fetch(force: true)
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.snapshot, "the full report must have loaded before measuring")
        let width = dashboardStageWidth
        let host = NSHostingView(rootView: ServerStatusView(store: store)
            .frame(width: width, alignment: .topLeading)
            .background(Color(nsColor: .windowBackgroundColor)))
        host.appearance = NSAppearance(named: .aqua)
        let natural = host.fittingSize
        XCTAssertLessThanOrEqual(natural.width, width + 1)
        XCTAssertLessThanOrEqual(natural.height, 580,
                                 "full Server report should fit at the default dashboard size; got \(natural.height)pt")
        try render(host, size: CGSize(width: width, height: natural.height), name: "hh174-server-full-report")
    }

    func testExternalAndBackupDrivesFitCompactStorageWidth() async throws {
        let store = MountedDriveStore(probe: {
            [MountedDriveCandidate(name: "External", path: "/Volumes/External", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 2_500_000_000),
             MountedDriveCandidate(name: "Time Machine", path: "/Volumes/Time Machine", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 75_000_000_000)]
        })
        await store.refresh()
        let width = (dashboardStageWidth - 16) / 3
        let view = MountedDriveUsageView(store: store).frame(width: width)
            .background(Color(nsColor: .windowBackgroundColor))
        let host = NSHostingView(rootView: view)
        host.appearance = NSAppearance(named: .aqua)
        XCTAssertLessThanOrEqual(host.fittingSize.width, width + 1)
        try render(host, size: CGSize(width: width, height: 170), name: "hh165-external-drives")
    }

    /// The capacity cards must follow the drives that are actually mounted,
    /// whatever they are named: no fixed "Time Machine" slot.  A Mac with no
    /// backup destination - or none, or three, or a backup volume renamed to
    /// ordinary storage - renders the drives it has and nothing else.
    func testCapacityCardsFollowMountedDrivesOfAnyName() async throws {
        var driveSets: [[MountedDriveCandidate]] = [
            // No external drives at all.
            [],
            // One ordinary external drive, no backup destination.
            [MountedDriveCandidate(name: "External", path: "/Volumes/External", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 143_000_000_000)],
            // A backup volume named without a space, plus repurposed storage:
            // names that must not be classified, filtered or dropped.
            [MountedDriveCandidate(name: "External", path: "/Volumes/External", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 143_000_000_000),
             MountedDriveCandidate(name: "TimeMachine500GB", path: "/Volumes/TimeMachine500GB", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 47_000_000_000),
             MountedDriveCandidate(name: "Storage", path: "/Volumes/Storage", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 490_000_000_000)],
        ]
        driveSets.append((0..<12).map { index in
            MountedDriveCandidate(name: "Drive \(index)", path: "/Volumes/Drive\(index)",
                isLocal: true, isHidden: false, isExternalPhysical: true,
                totalBytes: 500_000_000_000, availableBytes: 100_000_000_000)
        })
        for (index, candidates) in driveSets.enumerated() {
            let mounted = MountedDriveStore(probe: { candidates })
            await mounted.refresh()
            XCTAssertEqual(mounted.rows.count, candidates.count)
            let suite = "hh-capacity-cards-\(UUID().uuidString)"
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            preferences.set("This Mac", forKey: "dashboardHostScope")
            defer { preferences.removePersistentDomain(forName: suite) }
            let store = populatedStore(preferences)

            let quick = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: mounted)
                .environmentObject(store).defaultAppStorage(preferences))
            quick.appearance = NSAppearance(named: .aqua)
            let quickSize = quick.fittingSize
            XCTAssertEqual(quickSize.width, HogHunterPanel.panelWidth, accuracy: 1)
            XCTAssertGreaterThan(quickSize.height, 200)
            XCTAssertLessThanOrEqual(quickSize.height, HogHunterPanel.panelHeight)
            try render(quick, size: CGSize(width: HogHunterPanel.panelWidth, height: HogHunterPanel.panelHeight), name: "hh-capacity-quick-\(index)")

            let overviewSize = CGSize(width: HogHunterPanel.dashboardWidth, height: HogHunterPanel.dashboardHeight)
            let overview = NSHostingView(rootView: HogHunterPanel(mountedDrives: mounted)
                .environmentObject(store).defaultAppStorage(preferences)
                .frame(width: overviewSize.width, height: overviewSize.height))
            overview.appearance = NSAppearance(named: .aqua)
            XCTAssertLessThanOrEqual(overview.fittingSize.width, overviewSize.width + 1)
            try render(overview, size: overviewSize, name: "hh-capacity-cards-\(index)")
        }
    }

    /// The glance view puts the Mac on the left half and the server on the
    /// right half of every section.  This draws it with a server attached and
    /// checks that the panel keeps its fixed width and height ceiling.
    func testQuickViewSplitsMacLeftAndServerRight() async throws {
        let json = """
        {"generated_at": "2026-10-18T19:15:03Z", "host": "fleet-hetzner-nbg1",
         "devices": {"root": {"mount": "/", "free_bytes": 61000000000, "note": "301GB disk: OS"},
                     "fleet_extra": {"mount": "/mnt/fleet-extra", "free_bytes": 62000000000, "note": "246GB disk"}},
         "cpu": {"pct": 24.8, "load1": 3.07, "cores": 16},
         "memory": {"total_bytes": 32853925888, "used_bytes": 9095159808, "available_bytes": 23758766080},
         "processes": [
           {"pid": 11, "name": "node", "cpu_percent": 88.0, "memory_bytes": 2100000000, "container": "botfleet"},
           {"pid": 12, "name": "postgres", "cpu_percent": 41.0, "memory_bytes": 900000000},
           {"pid": 13, "name": "dockerd", "cpu_percent": 6.0, "memory_bytes": 300000000}]}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"coolify_ssh_host": "fleet-hetzner-nbg1"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let maintain = MaintainStore(supportDirectory: directory, repoRoot: directory,
                                     launcher: { _ in XCTFail("no launch"); return true },
                                     vpsFetcher: { _ in snapshot })
        maintain.vpsStore.fetch(force: true)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertNotNil(maintain.vpsStore.snapshot)

        let drives = MountedDriveStore(probe: {
            [MountedDriveCandidate(name: "External", path: "/Volumes/External", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 1_000_000_000_000, availableBytes: 622_000_000_000)]
        })
        await drives.refresh()
        let suite = "hh219-split-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = populatedStore(preferences, maintain: maintain)

        let quick = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences))
        quick.appearance = NSAppearance(named: .aqua)
        let size = quick.fittingSize
        XCTAssertEqual(size.width, HogHunterPanel.panelWidth, accuracy: 1)
        XCTAssertLessThanOrEqual(size.height, HogHunterPanel.panelHeight)
        try render(quick, size: size, name: "hh219-quick-split")
    }

    func testQuickViewAndInitialStorageRenderWithMountedDrives() async throws {
        let drives = MountedDriveStore(probe: {
            [MountedDriveCandidate(name: "External", path: "/Volumes/External", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 2_500_000_000),
             MountedDriveCandidate(name: "Time Machine", path: "/Volumes/Time Machine", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 75_000_000_000),
             MountedDriveCandidate(name: "Time Machine Archive", path: "/Volumes/Time Machine Archive", isLocal: true,
                                   isHidden: false, isExternalPhysical: true,
                                   totalBytes: 500_000_000_000, availableBytes: 5_000_000_000)]
        })
        await drives.refresh()
        XCTAssertEqual(drives.rows.count, 3)
        let suite = "hh174-dashboard-layout-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences.set("This Mac", forKey: "dashboardHostScope")
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = populatedStore(preferences)
        XCTAssertEqual(store.rows.count, 7)
        XCTAssertEqual(store.cpuMinuteHistory.bars(at: store.pulse.sampledAt).compactMap { $0 }.count, 30)

        let quick = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences))
        quick.appearance = NSAppearance(named: .aqua)
        let quickSize = quick.fittingSize
        XCTAssertEqual(quickSize.width, HogHunterPanel.panelWidth, accuracy: 1)
        XCTAssertGreaterThan(quickSize.height, 200)
        XCTAssertLessThanOrEqual(quickSize.height, HogHunterPanel.panelHeight)
        try render(quick, size: quickSize, name: "hh174-quick-external")

        for (name, size) in [
            ("minimum", CGSize(width: HogHunterPanel.dashboardMinimumWidth, height: 580)),
            ("default", CGSize(width: HogHunterPanel.dashboardWidth, height: HogHunterPanel.dashboardHeight))
        ] {
            let dashboard = NSHostingView(rootView: HogHunterPanel(initialTab: .storage, mountedDrives: drives)
                .environmentObject(store).defaultAppStorage(preferences)
                .frame(width: size.width, height: size.height))
            dashboard.appearance = NSAppearance(named: .aqua)
            XCTAssertLessThanOrEqual(dashboard.fittingSize.width, size.width + 1)
            try render(dashboard, size: size, name: "hh174-storage-\(name)")
        }

        let overviewSize = CGSize(width: HogHunterPanel.dashboardWidth, height: HogHunterPanel.dashboardHeight)
        let overview = NSHostingView(rootView: HogHunterPanel(mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences)
            .frame(width: overviewSize.width, height: overviewSize.height))
        overview.appearance = NSAppearance(named: .aqua)
        XCTAssertLessThanOrEqual(overview.fittingSize.width, overviewSize.width + 1)
        try render(overview, size: overviewSize, name: "hh174-overview-populated")
    }

    /// HH-252: the drop-down used to draw history bars whatever the CPU
    /// History Chart setting said.  It now follows the stored style, read
    /// from an injected suite so the test never writes UserDefaults.standard.
    func testQuickViewFollowsTheCpuHistoryChartStyle() async throws {
        let drives = MountedDriveStore(probe: { [] })
        await drives.refresh()
        var images: [String: Data] = [:]
        var heights: [String: CGFloat] = [:]
        for style in DashboardCpuChartStyle.allCases {
            let suite = "hh252-quick-chart-\(UUID().uuidString)"
            let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            defer { preferences.removePersistentDomain(forName: suite) }
            preferences.set(style.rawValue, forKey: DashboardCpuChartStyle.preferenceKey)
            let store = populatedStore(preferences)
            XCTAssertEqual(store.cpuMinuteHistory.bars(at: store.pulse.sampledAt).compactMap { $0 }.count, 30)

            let quick = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
                .environmentObject(store).defaultAppStorage(preferences))
            quick.appearance = NSAppearance(named: .aqua)
            let size = quick.fittingSize
            XCTAssertEqual(size.width, HogHunterPanel.panelWidth, accuracy: 1)
            XCTAssertLessThanOrEqual(size.height, HogHunterPanel.panelHeight)
            let name = "hh252-quick-chart-\(style == .line ? "line" : "bars")"
            try render(quick, size: size, name: name)
            images[style.rawValue] = try Data(contentsOf: URL(fileURLWithPath: renderDirectory)
                .appendingPathComponent(name + ".png"))
            heights[style.rawValue] = size.height
        }
        XCTAssertEqual(heights[DashboardCpuChartStyle.line.rawValue] ?? 0,
                       heights[DashboardCpuChartStyle.historyBars.rawValue] ?? -1, accuracy: 1,
                       "Switching the chart style must not change the drop-down's height")
        XCTAssertNotEqual(images[DashboardCpuChartStyle.line.rawValue],
                          images[DashboardCpuChartStyle.historyBars.rawValue],
                          "The drop-down must draw the chart style Settings chose")
    }

    func testActivityStageRendersAtMinimumAndGrownSizes() throws {
        let suite = "hh174-activity-layout-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        preferences.set("This Mac", forKey: "dashboardHostScope")
        defer { preferences.removePersistentDomain(forName: suite) }
        let store = populatedStore(preferences)
        XCTAssertEqual(store.rows.count, 7)

        for (name, size) in [
            ("minimum", CGSize(width: HogHunterPanel.dashboardMinimumWidth, height: 580)),
            ("grown", CGSize(width: 1050, height: 780))
        ] {
            let activity = NSHostingView(rootView: HogHunterPanel(initialTab: .activity)
                .environmentObject(store).defaultAppStorage(preferences)
                .frame(width: size.width, height: size.height))
            activity.appearance = NSAppearance(named: .aqua)
            XCTAssertLessThanOrEqual(activity.fittingSize.width, size.width + 1)
            XCTAssertLessThanOrEqual(activity.fittingSize.height, size.height + 1)
            try render(activity, size: size, name: "hh174-activity-\(name)")
        }
    }

    func testOverviewFitsAndHostActivityScrollsWithFullProcessLists() async throws {
        let suite = "hh-overview-scroll-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("This Mac", forKey: "dashboardHostScope")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"coolify_ssh_host":"fixture"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let longFeedback = String(repeating: "Extra diagnostic detail from the action. ", count: 60)
        let processes = (0..<30).map { index in
            VPSProcess(pid: 90000 + index, name: "Server worker \(index + 1)",
                startTime: Int64(index + 1), owner: "fixture", container: nil,
                cpuPercent: Double(95 - index), memoryBytes: 300_000_000,
                bootID: "fixture-boot", allowedActions: index == 0 ? [] : ["quit"],
                protectionReason: index == 0 ? longFeedback : nil)
        }
        let snapshot = VPSStatusSnapshot(generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: "Fixture server " + String(repeating: "with a longer hostname ", count: 8),
            devices: [
                "root": VPSDevice(mount: "/", freeBytes: 4_000_000_000, note: "500GB disk"),
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 7_000_000_000, note: "700GB disk"),
            ],
            cpu: try JSONDecoder().decode(VPSCPU.self, from: Data(#"{"pct":32,"load1":2.1,"cores":16}"#.utf8)),
            memory: try JSONDecoder().decode(VPSMemory.self, from: Data(#"{"total_bytes":32000000000,"used_bytes":12000000000,"available_bytes":20000000000}"#.utf8)),
            swap: VPSSwap(totalBytes: 8_000_000_000, usedBytes: 7_000_000_000, freeBytes: 1_000_000_000),
            processes: processes)
        let maintain = MaintainStore(supportDirectory: directory, repoRoot: directory,
            launcher: { _ in XCTFail("No maintenance action in a layout test"); return false },
            vpsFetcher: { _ in snapshot })
        maintain.vpsStore.setHost("fixture")
        maintain.vpsStore.fetch(force: true)
        for _ in 0..<100 where maintain.vpsStore.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let store = populatedStore(preferences, maintain: maintain, processCount: 30)
        XCTAssertGreaterThan(store.rows.count, 20)
        for _ in 0..<100 where maintain.vpsStore.snapshot == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(maintain.vpsStore.snapshot?.processes?.count, 30)
        XCTAssertFalse(store.tick(), "No live sampler in layout validation")
        var dashboardActivityHeights: [ActivityHeights] = []
        for (name, quick, size) in [
            ("quick", true, CGSize(width: 720, height: 640)),
            ("overview-minimum", false, CGSize(width: 860, height: 580)),
            ("overview-grown", false, CGSize(width: 1050, height: 780))
        ] {
            let view = HogHunterPanel(isQuickView: quick).environmentObject(store)
                .defaultAppStorage(preferences).frame(width: size.width, height: size.height)
            let host = NSHostingView(rootView: view)
            host.appearance = NSAppearance(named: .aqua)
            XCTAssertLessThanOrEqual(host.fittingSize.width, size.width + 1)
            XCTAssertLessThanOrEqual(host.fittingSize.height, size.height + 1)
            if quick {
                try render(host, size: size, name: "hh-overview-" + name)
                try render(host, size: size, name: "hh-overview-" + name + "-scrolled",
                           scrollToEnd: true, activitySurface: .quickView)
            } else {
                let height = try render(host, size: size, name: "hh-overview-" + name,
                                        activitySurface: .dashboard)
                dashboardActivityHeights.append(try XCTUnwrap(height))
            }
        }
        let minimum = try XCTUnwrap(dashboardActivityHeights.first)
        let grown = try XCTUnwrap(dashboardActivityHeights.dropFirst().first)
        XCTAssertGreaterThan(grown.mac, minimum.mac + 55, "Mac Activity should grow with the Dashboard")
        XCTAssertGreaterThan(grown.server, minimum.server + 55, "Server Activity should grow with the Dashboard")
        let drives = MountedDriveStore(probe: {
            (1...12).map { index in
                MountedDriveCandidate(name: "Fixture drive \(index)", path: "/Volumes/Fixture\(index)",
                    isLocal: true, isHidden: false, isExternalPhysical: true,
                    totalBytes: 500_000_000_000, availableBytes: 50_000_000_000)
            }
        })
        await drives.refresh()
        XCTAssertEqual(drives.rows.count, 12)
        for scope in HogHunterPanel.HostScope.allCases {
            preferences.set(scope.rawValue, forKey: "dashboardHostScope")
            for (name, size) in [("minimum", CGSize(width: 860, height: 580)),
                                 ("grown", CGSize(width: 1050, height: 780))] {
                let host = NSHostingView(rootView: HogHunterPanel(initialTab: .activity)
                    .environmentObject(store).defaultAppStorage(preferences)
                    .frame(width: size.width, height: size.height))
                host.appearance = NSAppearance(named: .aqua)
                let hostName = scope == .mac ? "mac" : "server"
                let filename = "hh-activity-\(hostName)-\(name)"
                try render(host, size: size, name: filename)
                try render(host, size: size, name: filename + "-scrolled", scrollToEnd: true)
            }
        }
        preferences.set("This Mac", forKey: "dashboardHostScope")
        let empty = HogStore(historyURL: directory.appendingPathComponent("empty.sqlite"),
            defaults: preferences, maintain: maintain, startImmediately: false)
        for (name, quick, size) in [("empty-quick", true, CGSize(width: 720, height: 640)),
                                   ("empty-minimum", false, CGSize(width: 860, height: 580))] {
            let host = NSHostingView(rootView: HogHunterPanel(isQuickView: quick, mountedDrives: drives)
                .environmentObject(empty).defaultAppStorage(preferences).frame(width: size.width, height: size.height))
            host.appearance = NSAppearance(named: .aqua)
            try render(host, size: size, name: "hh-overview-" + name)
        }
        XCTAssertGreaterThan(store.flaggedIssues.count, 3, "The fixture must fill the alert preview and overflow it")
        store.lastNotice = "Mac notice: " + longFeedback
        store.lastError = "Mac error: " + longFeedback
        // A protected fixture produces feedback without reaching the server runner.
        await store.serverControl.stop(process: processes[0], host: "")
        XCTAssertEqual(store.serverControl.lastOutcome, .refused(longFeedback))
        let crowded = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences).frame(width: 720, height: 640))
        crowded.appearance = NSAppearance(named: .aqua)
        try render(crowded, size: CGSize(width: 720, height: 640), name: "hh-overview-quick-many-drives")
        try render(crowded, size: CGSize(width: 720, height: 640), name: "hh-overview-quick-many-drives-scrolled",
                   scrollToEnd: true, activitySurface: .quickView)
        let crowdedDashboard = NSHostingView(rootView: HogHunterPanel(mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences).frame(width: 860, height: 580))
        crowdedDashboard.appearance = NSAppearance(named: .aqua)
        try render(crowdedDashboard, size: CGSize(width: 860, height: 580),
                   name: "hh-overview-many-drives-minimum", activitySurface: .dashboard)
        XCTAssertTrue(processes[1].can(action: "quit"))
        XCTAssertFalse(processes[0].can(action: "quit"))
        XCTAssertNil(maintain.lastError)
    }

    private func populatedStore(_ preferences: UserDefaults, maintain: MaintainStore? = nil, processCount: Int = 7) -> HogStore {
        let store = HogStore(historyURL: FileManager.default.temporaryDirectory
            .appendingPathComponent("hh174-populated-layout-\(UUID().uuidString).sqlite"),
            defaults: preferences, maintain: maintain, startImmediately: false)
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

        let processRows: [(String, Double, UInt64)] = [
            ("Browser", 180, 7_400_000_000),
            ("Code Editor", 122, 4_800_000_000),
            ("Design Tool", 71, 3_200_000_000),
            ("Photo Library", 38, 2_100_000_000),
            ("Video Call", 24, 1_500_000_000),
            ("Backup Helper", 15, 900_000_000),
            ("Terminal", 6, 420_000_000),
        ]
        let processes = (0..<processCount).map { index in
            let row = processRows[index % processRows.count]
            let pid = pid_t(90_000 + index)
            return ProcessSample(key: ProcessKey(pid: pid, startTime: UInt64(index + 1)),
                ppid: 1, uid: getuid(), name: processCount > 7 ? "\(row.0) \(index + 1)" : row.0,
                path: "/fixture/\(index)", cpuPercent: row.1, hasBaseline: true,
                footprintBytes: row.2, residentBytes: row.2, threadCount: 8,
                diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0, idleWakeupsPerSec: 0)
        }
        store.applyLayoutSnapshotForTest(Snapshot(pulse: pulse, processes: processes, hasBaseline: true),
            cpuHistory: (0..<30).map { Double(25 + ($0 * 13) % 55) },
            diskSpace: DiskSpace(freeBytes: 120_000_000_000, totalBytes: 500_000_000_000))
        return store
    }

    private var renderDirectory: String {
        ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("hh165-render").path
    }

    private enum ActivitySurface {
        case dashboard, quickView
    }

    private typealias ActivityHeights = (mac: CGFloat, server: CGFloat)

    private func outerScrollViews(in view: NSView) -> [NSScrollView] {
        if let scrollView = view as? NSScrollView { return [scrollView] }
        return view.subviews.flatMap { outerScrollViews(in: $0) }
    }

    private func scroll(_ list: NSScrollView, to point: NSPoint) {
        list.contentView.scroll(to: point)
        list.reflectScrolledClipView(list.contentView)
    }

    private func scrollToBottom(_ list: NSScrollView) {
        guard let document = list.documentView else { return }
        let clip = list.contentView.bounds
        let y = document.isFlipped ? max(document.bounds.minY, document.bounds.maxY - clip.height) : document.bounds.minY
        scroll(list, to: NSPoint(x: clip.minX, y: y))
    }

    private func assertIndependentActivityScroll(in host: NSView, surface: ActivitySurface) throws -> ActivityHeights {
        let viewports = outerScrollViews(in: host).map { scrollView in
            (scrollView: scrollView, frame: scrollView.contentView.convert(scrollView.contentView.bounds, to: host))
        }
        // Quick View may add a third, full-width scroll view when the
        // summary caps; only the half-width Activity lanes are counted
        // below, which is the behavior this assertion covers.
        let lists = viewports.filter { $0.frame.width < host.bounds.width / 2 }
            .sorted { $0.frame.minX < $1.frame.minX }
        XCTAssertEqual(lists.count, 2, "Mac and Server Activity must each have a scroll view")
        let mac = try XCTUnwrap(lists.first)
        let server = try XCTUnwrap(lists.dropFirst().first)
        XCTAssertLessThanOrEqual(mac.frame.maxX, server.frame.minX + 1)
        XCTAssertEqual(mac.frame.midY, server.frame.midY, accuracy: 2, "The lists must sit side by side")
        for list in lists {
            XCTAssertGreaterThanOrEqual(list.frame.height, 90, "The Activity list needs room for multiple rows")
            XCTAssertTrue(host.bounds.insetBy(dx: -1, dy: -1).contains(list.frame),
                          "The Activity viewport must be wholly visible")
        }
        if surface == .dashboard {
            let summaries = viewports.filter { $0.frame.width >= host.bounds.width / 2 }
            XCTAssertEqual(summaries.count, 1, "Dashboard needs a separate resource summary viewport")
            let summary = try XCTUnwrap(summaries.first)
            XCTAssertGreaterThanOrEqual(summary.frame.height, 90, "The summary must stay visible at the minimum Dashboard size")
            XCTAssertFalse(summary.frame.intersects(mac.frame), "The resource summary must have its own viewport")
            XCTAssertFalse(summary.frame.intersects(server.frame), "The resource summary must have its own viewport")
        }

        for (list, other) in [(mac.scrollView, server.scrollView), (server.scrollView, mac.scrollView)] {
            let start = list.contentView.bounds.origin
            let otherStart = other.contentView.bounds.minY
            scrollToBottom(list)
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(abs(list.contentView.bounds.minY - start.y), 75,
                                 "The full list must scroll past several rows")
            XCTAssertEqual(other.contentView.bounds.minY, otherStart, accuracy: 1,
                           "Scrolling one host must not move the other host")
            scroll(list, to: start)
        }
        return (mac.frame.height, server.frame.height)
    }

    @discardableResult
    private func render<V: View>(_ host: NSHostingView<V>, size: CGSize, name: String,
                                 scrollToEnd: Bool = false, activitySurface: ActivitySurface? = nil) throws -> ActivityHeights? {
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        let activityHeights = try activitySurface.map { try assertIndependentActivityScroll(in: host, surface: $0) }
        if scrollToEnd {
            let lists = outerScrollViews(in: host).filter {
                ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height
            }
            XCTAssertFalse(lists.isEmpty, "The full process list must scroll past the visible rows")
            for list in lists { scrollToBottom(list) }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
            host.layoutSubtreeIfNeeded()
        }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let directory = renderDirectory
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
        // Legacy component fixtures size to their intrinsic content once
        // attached to a window. Compare the settled pre-hover viewport, not
        // the requested outer size, so this checks hover rather than sizing.
        let preHoverSize = host.bounds.size
        // Deliver pointer motion to this fixture window only. No global
        // pointer, sampler, process action or server request is involved.
        window.acceptsMouseMovedEvents = true
        for point in [NSPoint(x: size.width * 0.35, y: size.height * 0.25),
                      NSPoint(x: size.width * 0.8, y: size.height * 0.2)] {
            if let event = NSEvent.mouseEvent(with: .mouseMoved, location: point,
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                clickCount: 0, pressure: 0) {
                window.sendEvent(event)
            }
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, preHoverSize, "Hover must not resize the activity area")
        host.cacheDisplay(in: host.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            .write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + "-hover.png"))
        window.contentView = nil
        return activityHeights
    }

    private func probeProcessSample(index: Int) -> ProcessSample {
        ProcessSample(key: ProcessKey(pid: pid_t(90_000 + index), startTime: UInt64(index + 1)),
            ppid: 1, uid: getuid(), name: "Server worker \(index + 1)",
            path: "/fixture/\(index)", cpuPercent: Double(95 - index), hasBaseline: true,
            footprintBytes: 300_000_000, residentBytes: 300_000_000, threadCount: 8,
            diskReadBytesPerSec: 0, diskWriteBytesPerSec: 0, idleWakeupsPerSec: 0)
    }

    /// HH#431 (Sentry): the uncapped summary VStack can push the whole
    /// quick-view content past the fixed 640pt frame — a full page of
    /// drives plus flagged-issue banners plus feedback clips the header
    /// off the top and the feedback off the bottom.  The fix is
    /// ViewThatFits: the summary stays at its natural height whenever it
    /// fits, and only the overfull case falls back to a bounded scroll
    /// region.  This test renders that worst case and asserts the panel
    /// actually fits: the fallback scroll view is present, and the top
    /// and bottom padding strips of the render hold background only.


    func testQuickViewWorstCaseFitsWithoutClipping() async throws {
        let suite = "hh431-worst-case-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("This Mac", forKey: "dashboardHostScope")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"coolify_ssh_host":"fixture"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let serverProcesses: [VPSProcess] = (0..<30).map { index in
            VPSProcess(pid: 90000 + index, name: "Server worker \(index + 1)",
                startTime: Int64(index + 1), owner: "fixture", container: nil,
                cpuPercent: Double(95 - index), memoryBytes: 300_000_000,
                bootID: "fixture-boot", allowedActions: index == 0 ? [] : ["quit"], protectionReason: nil)
        }
        let snapshot = VPSStatusSnapshot(generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: "Fixture server",
            devices: [
                "root": VPSDevice(mount: "/", freeBytes: 8_000_000_000, note: "301GB disk"),
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 5_000_000_000, note: "246GB disk"),
            ],
            cpu: try JSONDecoder().decode(VPSCPU.self, from: Data(#"{"pct":32,"load1":2.1,"cores":16}"#.utf8)),
            memory: try JSONDecoder().decode(VPSMemory.self, from: Data(#"{"total_bytes":32000000000,"used_bytes":12000000000,"available_bytes":20000000000}"#.utf8)),
            processes: serverProcesses)
        let maintain = MaintainStore(supportDirectory: directory, repoRoot: directory,
            launcher: { _ in XCTFail("No maintenance action in a layout test"); return false },
            vpsFetcher: { _ in snapshot })
        maintain.vpsStore.setHost("fixture")
        maintain.vpsStore.fetch(force: true)
        for _ in 0..<100 where maintain.vpsStore.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let store = populatedStore(preferences, maintain: maintain, processCount: 30)
        // Drive the worst case: critical Mac disk, memory pressure, and heat.
        var pulse = MachinePulse.empty
        pulse.cpuPercent = 68
        pulse.visibleCpuPercent = 61
        pulse.coreCount = 12
        pulse.readableProcessCount = 7
        pulse.memoryUsedBytes = 24_000_000_000
        pulse.totalMemoryBytes = 32_000_000_000
        pulse.swapUsedBytes = 6_000_000_000
        pulse.swapTotalBytes = 12_000_000_000
        pulse.pressure = .critical
        pulse.thermalState = .critical
        pulse.batteryPercent = 67
        pulse.isCharging = false
        pulse.powerSource = "Battery Power"
        pulse.sampledAt = Date()
        let samples: [ProcessSample] = (0..<30).map { probeProcessSample(index: $0) }
        let probeSnapshot = Snapshot(pulse: pulse, processes: samples, hasBaseline: true)
        let probeHistory: [Double] = (0..<30).map { Double(25 + ($0 * 13) % 55) }
        let probeDisk = DiskSpace(freeBytes: 20_000_000_000, totalBytes: 500_000_000_000)
        store.applyLayoutSnapshotForTest(probeSnapshot, cpuHistory: probeHistory, diskSpace: probeDisk)
        store.lastNotice = "Probe notice: a maintenance step finished."
        store.lastError = "Probe error: a refresh failed and will retry."
        XCTAssertGreaterThanOrEqual(store.flaggedIssues.count, 4, "The test must actually build the worst case, not an empty panel")
        let drives = MountedDriveStore(probe: {
            (1...12).map { index in
                MountedDriveCandidate(name: "Fixture drive \(index)", path: "/Volumes/Fixture\(index)",
                    isLocal: true, isHidden: false, isExternalPhysical: true,
                    totalBytes: 500_000_000_000, availableBytes: 50_000_000_000)
            }
        })
        await drives.refresh()
        let host = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences).frame(width: 720, height: 640))
        host.appearance = NSAppearance(named: .aqua)
        Self.awaitQuickViewSettled(host)
        try render(host, size: CGSize(width: 720, height: 640), name: "hh431-worst-case-quick")
        // The fallback was chosen: the summary's own scroll region exists,
        // found by identifier, and its document is taller than its frame,
        // so it genuinely scrolls instead of merely being present.
        let fallback = Self.fallbackScrollView(in: host)
        XCTAssertNotNil(fallback, "The overfull panel must fall back to the bounded summary scroll region")
        if let fallback {
            XCTAssertEqual(fallback.frame.height, HogHunterPanel.quickViewSummaryFallbackHeight, accuracy: 2,
                "The fallback scroll region must be capped at the fallback height")
        }
        // Nothing is clipped: the top and bottom padding strips of the
        // render hold panel background only.
        let renderDir = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("hh165-render").path
        let png = URL(fileURLWithPath: renderDir).appendingPathComponent("hh431-worst-case-quick.png")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: png)), "The worst-case render must decode")
        // The render's top edge carries a black margin (display rows 0..<16
        // are black) while the bottom edge is white to the frame, so the
        // margin pins down which end of the rep's y axis is the display top.
        let scale = Self.quickViewPixelScale(rep)
        func px(_ points: CGFloat) -> Int { Int((points * scale).rounded()) }
        let flipY = !Self.repYIsDisplayTop(rep)
        func displayY(_ y: Int) -> Int { flipY ? rep.pixelsHigh - 1 - y : y }
        let topLo = min(displayY(px(10)), displayY(px(18))), topHi = max(displayY(px(10)), displayY(px(18)))
        let bottomLo = min(displayY(px(624)), displayY(px(638))), bottomHi = max(displayY(px(624)), displayY(px(638)))
        let feedbackLo = min(displayY(px(550)), displayY(px(626))), feedbackHi = max(displayY(px(550)), displayY(px(626)))
        XCTAssertLessThan(Self.stripDeviatingFraction(rep, yRange: topLo..<topHi), 0.001, "Content is clipped off the top of the quick view")
        XCTAssertLessThan(Self.stripDeviatingFraction(rep, yRange: bottomLo..<bottomHi), 0.001, "Content is clipped off the bottom of the quick view")
        XCTAssertGreaterThan(Self.redPixelCount(rep, yRange: feedbackLo..<feedbackHi), 50, "The probe error line is missing from the bottom of the quick view")
    }

    /// The common case must take the uncapped layout: with two drives, no
    /// flagged issues, and no feedback, the summary is at its natural
    /// height and no bounded scroll region appears.
    func testQuickViewCommonCaseTakesUncappedSummary() async throws {
        let suite = "hh431-common-case-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("This Mac", forKey: "dashboardHostScope")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"coolify_ssh_host":"fixture"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let snapshot = VPSStatusSnapshot(generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: "Fixture server",
            devices: ["root": VPSDevice(mount: "/", freeBytes: 120_000_000_000, note: "301GB disk")],
            cpu: try JSONDecoder().decode(VPSCPU.self, from: Data(#"{"pct":32,"load1":2.1,"cores":16}"#.utf8)),
            memory: try JSONDecoder().decode(VPSMemory.self, from: Data(#"{"total_bytes":32000000000,"used_bytes":12000000000,"available_bytes":20000000000}"#.utf8)),
            processes: [])
        let maintain = MaintainStore(supportDirectory: directory, repoRoot: directory,
            launcher: { _ in XCTFail("No maintenance action in a layout test"); return false },
            vpsFetcher: { _ in snapshot })
        maintain.vpsStore.setHost("fixture")
        maintain.vpsStore.fetch(force: true)
        for _ in 0..<100 where maintain.vpsStore.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let store = populatedStore(preferences, maintain: maintain, processCount: 7)
        XCTAssertLessThanOrEqual(store.flaggedIssues.count, 2, "The common case must have at most the populated store's own warning issues")
        let drives = MountedDriveStore(probe: {
            (1...2).map { index in
                MountedDriveCandidate(name: "Fixture drive \(index)", path: "/Volumes/Fixture\(index)",
                    isLocal: true, isHidden: false, isExternalPhysical: true,
                    totalBytes: 500_000_000_000, availableBytes: 250_000_000_000)
            }
        })
        await drives.refresh()
        let host = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences).frame(width: 720, height: 640))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(origin: .zero, size: CGSize(width: 720, height: 640))
        Self.awaitQuickViewSettled(host)
        try render(host, size: CGSize(width: 720, height: 640), name: "hh431-common-case-quick")
        // No bounded summary scroll view exists: the summary is not wrapped
        // in any scroll region, so it renders at its natural height.  The
        // top strip of the render holds background only, proving the stack
        // fits and nothing is pushed off the top.
        XCTAssertNil(Self.fallbackScrollView(in: host), "The common case must not fall back to the bounded summary scroll region")
        let renderDir = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("hh165-render").path
        let png = URL(fileURLWithPath: renderDir).appendingPathComponent("hh431-common-case-quick.png")
        let rep = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: png)), "The common-case render must exist to check for clipping")
        let scale = Self.quickViewPixelScale(rep)
        func px(_ points: CGFloat) -> Int { Int((points * scale).rounded()) }
        let flipY = !Self.repYIsDisplayTop(rep)
        func displayY(_ y: Int) -> Int { flipY ? rep.pixelsHigh - 1 - y : y }
        let topLo = min(displayY(px(10)), displayY(px(18))), topHi = max(displayY(px(10)), displayY(px(18)))
        XCTAssertLessThan(Self.stripDeviatingFraction(rep, yRange: topLo..<topHi), 0.001, "Content is clipped off the top of the quick view")
    }

    func testQuickViewShortSummaryManyProcessesStaysUncapped() async throws {
        let suite = "hh431-middle-case-\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: suite)!
        defer { preferences.removePersistentDomain(forName: suite) }
        preferences.set("This Mac", forKey: "dashboardHostScope")
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(#"{"coolify_ssh_host":"fixture"}"#.utf8)
            .write(to: directory.appendingPathComponent("config.json"))
        let snapshot = VPSStatusSnapshot(generatedAt: ISO8601DateFormatter().string(from: Date()),
            host: "Fixture server",
            devices: ["root": VPSDevice(mount: "/", freeBytes: 120_000_000_000, note: "301GB disk")],
            cpu: try JSONDecoder().decode(VPSCPU.self, from: Data(#"{"pct":32,"load1":2.1,"cores":16}"#.utf8)),
            memory: try JSONDecoder().decode(VPSMemory.self, from: Data(#"{"total_bytes":32000000000,"used_bytes":12000000000,"available_bytes":20000000000}"#.utf8)),
            processes: [])
        let maintain = MaintainStore(supportDirectory: directory, repoRoot: directory,
            launcher: { _ in XCTFail("No maintenance action in a layout test"); return false },
            vpsFetcher: { _ in snapshot })
        maintain.vpsStore.setHost("fixture")
        maintain.vpsStore.fetch(force: true)
        for _ in 0..<100 where maintain.vpsStore.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        let store = populatedStore(preferences, maintain: maintain, processCount: 30)
        XCTAssertLessThanOrEqual(store.flaggedIssues.count, 2, "The common case must have at most the populated store's own warning issues")
        let drives = MountedDriveStore(probe: {
            (1...2).map { index in
                MountedDriveCandidate(name: "Fixture drive \(index)", path: "/Volumes/Fixture\(index)",
                    isLocal: true, isHidden: false, isExternalPhysical: true,
                    totalBytes: 500_000_000_000, availableBytes: 250_000_000_000)
            }
        })
        await drives.refresh()
        let host = NSHostingView(rootView: HogHunterPanel(isQuickView: true, mountedDrives: drives)
            .environmentObject(store).defaultAppStorage(preferences).frame(width: 720, height: 640))
        host.appearance = NSAppearance(named: .aqua)
        host.frame = CGRect(origin: .zero, size: CGSize(width: 720, height: 640))
        Self.awaitQuickViewSettled(host)
        XCTAssertNil(Self.fallbackScrollView(in: host), "A short summary must not be capped just because many processes are listed")
    }

    /// The pixel helpers must work at a 1x backing store, not just on the
    /// Retina display this Mac renders at: the CI runner's virtual display
    /// is 1x, and hard-coded 2x rows would miss the image there (Kody,
    /// HH#431).  Synthetic reps, so no screen scale is involved.
    func testQuickViewPixelChecksWorkAtOneXScale() {
        func whiteRep(width: Int, height: Int) -> NSBitmapImageRep {
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
                bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                colorSpaceName: .deviceRGB, bytesPerRow: width * 4, bitsPerPixel: 32)!
            rep.bitmapData?.initialize(repeating: 255, count: height * width * 4)
            return rep
        }
        let oneX = whiteRep(width: 720, height: 640)
        XCTAssertEqual(Self.quickViewPixelScale(oneX), 1, "A 720-wide rep is 1x")
        XCTAssertLessThan(Self.stripDeviatingFraction(oneX, yRange: 10..<18), 0.001, "A uniform strip is uniform at 1x")
        // Red error text in the feedback zone (550..626pt): every pixel of
        // the band, so the sampler finds it at any stride.
        for y in 560..<620 {
            for x in 60..<660 {
                var pixel = [220, 40, 40, 255]
                oneX.setPixel(&pixel, atX: x, y: y)
            }
        }
        XCTAssertGreaterThan(Self.redPixelCount(oneX, yRange: 0..<640), 50, "Red text pixels are found at 1x")
        let twoX = whiteRep(width: 1440, height: 1280)
        XCTAssertEqual(Self.quickViewPixelScale(twoX), 2, "A 1440-wide rep is 2x")
        XCTAssertLessThan(Self.stripDeviatingFraction(twoX, yRange: 20..<36), 0.001, "A uniform strip is uniform at 2x")
    }

    private static func scrollViewFrames(in view: NSView) -> [CGRect] {
        var frames: [CGRect] = []
        func walk(_ v: NSView) {
            if let scroll = v as? NSScrollView {
                frames.append(scroll.frame)
            }
            for child in v.subviews { walk(child) }
        }
        walk(view)
        return frames
    }

    /// The summary's fallback scroll region: the only scroll view that
    /// spans the full content width.  The activity lanes are half-width
    /// by construction, so width — unlike height, which a lane can
    /// coincide with — identifies the summary's own region (Kody, HH#431).
    /// (The region also carries an accessibility identifier for UI-test
    /// lookup, but SwiftUI does not surface it on the NSView in AppKit
    /// hosting — verified by dumping the view tree — so the unit tests
    /// use the structural width instead.)
    private static func fallbackScrollView(in view: NSView) -> NSScrollView? {
        scrollViews(in: view).first { $0.frame.width > 600 }
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        var found: [NSScrollView] = []
        if let scroll = view as? NSScrollView { found.append(scroll) }
        for sub in view.subviews { found.append(contentsOf: scrollViews(in: sub)) }
        return found
    }

    /// Pump the run loop until the quick view's layout settles.  The
    /// summary-cap decision arrives via onGeometryChange after the first
    /// layout pass, so the scroll-view frames can change once after the
    /// initial layout; poll until they are unchanged across two samples
    /// (or 2s elapse).
    private static func awaitQuickViewSettled(_ host: NSView) {
        var previous: [CGRect] = []
        var stable = 0
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            host.layoutSubtreeIfNeeded()
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            let frames = scrollViewFrames(in: host)
            if frames == previous {
                stable += 1
                if stable >= 2 { return }
            } else {
                stable = 0
                previous = frames
            }
        }
    }

    /// True when every sampled pixel in the strip is within a small
    /// tolerance of the strip's median color — i.e. the strip holds
    /// background only.  The sample window stays clear of the rounded
    /// corners and the menu-bar beak.
    /// True when the rep's y=0 is the display top: the render's top edge
    /// carries a black margin (display rows 0..<16 are black) while the
    /// bottom edge is white to the frame.
    private static func repYIsDisplayTop(_ rep: NSBitmapImageRep) -> Bool {
        // Sample inside the black top margin (~8pt tall) at any backing
        // scale: 4pt is 8px at 2x and 4px at 1x.
        let y = max(1, rep.pixelsHigh / 160)
        guard let color = rep.colorAt(x: rep.pixelsWide / 2, y: y) else { return true }
        return color.redComponent < 0.1 && color.greenComponent < 0.1 && color.blueComponent < 0.1
    }

    /// Device scale of a 720pt-wide quick-view render, derived from the
    /// rep itself — never assumed to be Retina (Kody, HH#431: a 1x backing
    /// store, including a hosted CI runner's virtual display, makes
    /// hard-coded 2x pixel rows miss the image entirely).
    private static func quickViewPixelScale(_ rep: NSBitmapImageRep) -> CGFloat {
        max(1, CGFloat(rep.pixelsWide) / 720)
    }

    /// Fraction of sampled pixels in a horizontal strip that deviate from
    /// the strip's median color by more than 12 per channel. A strip with no
    /// content in it is one flat color (modulo antialiasing), so the fraction
    /// is ~0; a strip with clipped content crossing it is measurably higher.
    /// The strip avoids the rounded corners and the menu-bar beak.
    private static func stripDeviatingFraction(_ rep: NSBitmapImageRep, yRange: Range<Int>) -> Double {
        let width = rep.pixelsWide
        let scale = quickViewPixelScale(rep)
        let x0 = Int((30 * scale).rounded())
        let x1 = min(width - x0, Int((690 * scale).rounded()))
        let step = max(1, Int((2.5 * scale).rounded()))
        var rs: [Int] = [], gs: [Int] = [], bs: [Int] = []
        for y in yRange {
            for x in stride(from: x0, to: x1, by: step) {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
                color.getRed(&r, green: &g, blue: &b, alpha: nil)
                rs.append(Int(r * 255)); gs.append(Int(g * 255)); bs.append(Int(b * 255))
            }
        }
        guard !rs.isEmpty else { return 1 }
        func median(_ values: [Int]) -> Int { values.sorted()[values.count / 2] }
        let mr = median(rs), mg = median(gs), mb = median(bs)
        var bad = 0
        for i in rs.indices {
            if abs(rs[i] - mr) > 12 || abs(gs[i] - mg) > 12 || abs(bs[i] - mb) > 12 { bad += 1 }
        }
        return Double(bad) / Double(rs.count)
    }

    /// Count of red-text pixels (the probe error line is red) in a horizontal
    /// band. Distinguishes "feedback present and fully visible" from
    /// "feedback clipped away", which a uniformity check alone cannot.
    private static func redPixelCount(_ rep: NSBitmapImageRep, yRange: Range<Int>) -> Int {
        let scale = quickViewPixelScale(rep)
        let x0 = Int((30 * scale).rounded())
        let x1 = min(rep.pixelsWide - x0, Int((650 * scale).rounded()))
        let step = max(1, Int((1.5 * scale).rounded()))
        var count = 0
        for y in yRange {
            for x in stride(from: x0, to: x1, by: step) {
                guard let color = rep.colorAt(x: x, y: y) else { continue }
                if color.redComponent > 0.59 && color.greenComponent < 0.43 && color.blueComponent < 0.43 { count += 1 }
            }
        }
        return count
    }


}
