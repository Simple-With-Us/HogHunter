import XCTest
@testable import HogHunter

@MainActor
final class FlaggedIssuesTests: XCTestCase {
    func testPriorityOrdering() {
        XCTAssertTrue(FlaggedPriority.critical < FlaggedPriority.high)
        XCTAssertTrue(FlaggedPriority.high < FlaggedPriority.medium)
        XCTAssertTrue(FlaggedPriority.medium < FlaggedPriority.low)
        XCTAssertTrue(FlaggedPriority.low < FlaggedPriority.info)

        let sorted = [FlaggedPriority.info, FlaggedPriority.critical, FlaggedPriority.medium].sorted()
        XCTAssertEqual(sorted, [.critical, .medium, .info])
    }

    func testEvaluatorFlagsCriticalMacDisk() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-disk-\(UUID().uuidString).sqlite")
        )
        // Simulate low disk
        store.setDiskSpaceForTest(DiskSpace(freeBytes: 5 * 1024 * 1024 * 1024, totalBytes: 500 * 1024 * 1024 * 1024))

        let issues = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: nil,
            vpsError: nil,
            vpsConfigured: false
        )

        let diskIssues = issues.filter { $0.category == .disk && $0.host == .mac }
        XCTAssertFalse(diskIssues.isEmpty)
        XCTAssertEqual(diskIssues.first?.priority, .critical)
        XCTAssertEqual(diskIssues.first?.id, "mac.disk.critical")
    }

    func testEvaluatorFlagsServerFleetExtra() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-server-\(UUID().uuidString).sqlite")
        )

        let snap = VPSStatusSnapshot(
            generatedAt: "2026-10-25T12:00:00Z",
            host: "fleet-hetzner-nbg1",
            devices: [
                "root": VPSDevice(mount: "/", freeBytes: 150 * 1024 * 1024 * 1024, note: "300GB disk: root"),
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 8 * 1024 * 1024 * 1024, note: "1TB disk: extra volume /mnt/fleet-extra")
            ]
        )

        let issues = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: snap,
            vpsError: nil,
            vpsConfigured: true
        )

        let extraIssues = issues.filter { $0.id == "server.disk.extra.critical" }
        XCTAssertFalse(extraIssues.isEmpty)
        XCTAssertEqual(extraIssues.first?.priority, .critical)
        XCTAssertEqual(extraIssues.first?.host, .server)
        XCTAssertEqual(extraIssues.first?.category, .disk)
    }

    func testEvaluatorFlagsServerUnreachable() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-err-\(UUID().uuidString).sqlite")
        )

        let issues = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: nil,
            vpsError: "ssh: connect to host 167.233.254.55 port 22: Connection refused",
            vpsConfigured: true
        )

        let errIssues = issues.filter { $0.id == "server.unreachable" }
        XCTAssertFalse(errIssues.isEmpty)
        XCTAssertEqual(errIssues.first?.priority, .high)
        XCTAssertEqual(errIssues.first?.host, .server)
    }

    /// With a snapshot in hand and refresh failing, a server issue must say
    /// its numbers come from the last successful reading: on 2026-11-04 a
    /// frozen snapshot kept reporting a full fleet-extra for hours after
    /// the space was freed.
    func testEvaluatorMarksServerIssuesStaleWhileRefreshFails() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-stale-\(UUID().uuidString).sqlite")
        )

        let snap = VPSStatusSnapshot(
            generatedAt: "2026-11-04T12:00:00Z",
            host: "fleet-hetzner-nbg1",
            devices: [
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 8 * 1024 * 1024 * 1024, note: "extra volume")
            ]
        )

        let stale = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: snap,
            vpsError: "mux_client_request_session: read from master failed: Broken pipe",
            vpsConfigured: true
        )
        let staleExtra = stale.first { $0.id == "server.disk.extra.critical" }
        XCTAssertTrue(staleExtra?.message.contains("last successful reading") == true,
                      "got: \(staleExtra?.message ?? "no issue")")

        let fresh = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: snap,
            vpsError: nil,
            vpsConfigured: true
        )
        let freshExtra = fresh.first { $0.id == "server.disk.extra.critical" }
        XCTAssertFalse(freshExtra?.message.contains("last successful reading") == true)

        // Age-based staleness with no error — polling stalled quietly —
        // gets the note too, in its shorter form: the numbers are old, but
        // nothing has said the server is not answering.
        let aged = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: snap,
            vpsError: nil,
            vpsConfigured: true,
            vpsStale: true
        )
        let agedExtra = aged.first { $0.id == "server.disk.extra.critical" }
        XCTAssertTrue(agedExtra?.message.contains("last successful reading") == true,
                      "got: \(agedExtra?.message ?? "no issue")")
        XCTAssertFalse(agedExtra?.message.contains("not answering") == true)
    }

    func testEveryDiskAndServerIssueCarriesAnAction() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-actions-\(UUID().uuidString).sqlite")
        )
        // 88% used: the medium Mac warning that used to have no button.
        store.setDiskSpaceForTest(DiskSpace(freeBytes: 60 * 1024 * 1024 * 1024, totalBytes: 500 * 1024 * 1024 * 1024))
        let snap = VPSStatusSnapshot(
            generatedAt: "2026-10-25T12:00:00Z",
            host: "fleet-hetzner-nbg1",
            devices: [
                "root": VPSDevice(mount: "/", freeBytes: 5 * 1024 * 1024 * 1024, note: "root"),
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 8 * 1024 * 1024 * 1024, note: "extra")
            ]
        )
        let issues = FlaggedIssueEvaluator.evaluate(macStore: store, vpsSnapshot: snap, vpsError: nil, vpsConfigured: true)
        XCTAssertEqual(issues.first { $0.id == "mac.disk.warning" }?.actionTitle, "Clean")
        for id in ["server.disk.root.critical", "server.disk.extra.critical"] {
            XCTAssertEqual(issues.first { $0.id == id }?.actionTitle, "Retry", "\(id) must offer the existing re-read")
        }
        // The phone mapping reuses the same titles behind its existing opt-ins.
        let allowed = CompanionServerStatusBuilder.IssueActionsAllowed(quit: true, clean: true, refresh: true)
        let phone = CompanionServerStatusBuilder.issues(issues, allowed: allowed)
        XCTAssertEqual(phone.first { $0.id == "mac.disk.warning" }?.action, "clean")
        XCTAssertEqual(phone.first { $0.id == "server.disk.root.critical" }?.action, "retry")
        XCTAssertTrue(CompanionServerStatusBuilder.issues(issues, allowed: .none).allSatisfy { $0.action == nil },
                      "no opt-in, no phone action")
    }

    func testEvaluatorPrioritizesIssues() {
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-prio-\(UUID().uuidString).sqlite")
        )
        // High mac disk (92% used, <95% but >=90%) + critical server extra (<15GB)
        store.setDiskSpaceForTest(DiskSpace(freeBytes: 40 * 1024 * 1024 * 1024, totalBytes: 500 * 1024 * 1024 * 1024))

        let snap = VPSStatusSnapshot(
            generatedAt: "2026-10-25T12:00:00Z",
            host: "fleet-hetzner-nbg1",
            devices: [
                "root": VPSDevice(mount: "/", freeBytes: 150 * 1024 * 1024 * 1024, note: "300GB disk: root"),
                "fleet_extra": VPSDevice(mount: "/mnt/fleet-extra", freeBytes: 5 * 1024 * 1024 * 1024, note: "1TB disk: extra")
            ]
        )

        let issues = FlaggedIssueEvaluator.evaluate(
            macStore: store,
            vpsSnapshot: snap,
            vpsError: nil,
            vpsConfigured: true
        )

        // Critical must precede High
        XCTAssertGreaterThanOrEqual(issues.count, 2)
        XCTAssertEqual(issues[0].priority, .critical)
        XCTAssertEqual(issues[1].priority, .high)
    }
    // MARK: - HH-256: runaway CPU from the full live sample

    /// A minimal `ProcessSample` factory, matching the one in
    /// `AlertCandidatesTests.swift`.  `uid` defaults to the test process's
    /// own user so `ProcessControl` treats the sample as quittable; pass
    /// another uid or a denylisted name for a protected hog.
    private func hhSample(
        pid: pid_t,
        start: UInt64,
        name: String,
        cpu: Double,
        memory: UInt64,
        uid: uid_t? = nil
    ) -> ProcessSample {
        ProcessSample(
            key: ProcessKey(pid: pid, startTime: start),
            ppid: 1,
            uid: uid ?? getuid(),
            name: name,
            path: "",
            cpuPercent: cpu,
            hasBaseline: true,
            footprintBytes: memory,
            residentBytes: memory,
            threadCount: 1,
            diskReadBytesPerSec: 0,
            diskWriteBytesPerSec: 0,
            idleWakeupsPerSec: 0
        )
    }

    /// Thirty large, idle decoys plus one small process pinning five cores:
    /// ranked by Memory the hog sits far outside the displayed top 25.
    private func hhProcesses(hogName: String = "Hog") -> [ProcessSample] {
        var processes: [ProcessSample] = (0..<30).map { i in
            hhSample(pid: pid_t(1_000 + i), start: 1, name: "Decoy\(i)", cpu: 10, memory: 2_000_000_000)
        }
        processes.append(hhSample(pid: 4_242, start: 777, name: hogName, cpu: 500, memory: 1_000_000))
        return processes
    }

    private func hhStore(grouping: HogGrouping, sort: HogSort) -> HogStore {
        let defaults = UserDefaults(suiteName: "flagged-hh256-\(UUID().uuidString)")!
        let store = HogStore(
            historyURL: URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("flagged-hh256-\(UUID().uuidString).sqlite"),
            defaults: defaults,
            startImmediately: false
        )
        store.grouping = grouping
        store.sort = sort
        return store
    }

    private func hhApply(_ store: HogStore, processes: [ProcessSample], at date: Date, pressure: MemoryPressure = .normal) {
        var pulse = MachinePulse.empty
        pulse.sampledAt = date
        pulse.pressure = pressure
        store.applyLayoutSnapshotForTest(
            Snapshot(pulse: pulse, processes: processes, hasBaseline: true),
            cpuHistory: [],
            diskSpace: DiskSpace(freeBytes: 120 * 1024 * 1024 * 1024, totalBytes: 500 * 1024 * 1024 * 1024)
        )
    }

    private func hhEvaluate(_ store: HogStore) -> [FlaggedIssue] {
        FlaggedIssueEvaluator.evaluate(macStore: store, vpsSnapshot: nil, vpsError: nil, vpsConfigured: false)
    }

    func testRunawayCPUWarningComesFromFullSampleWhenHogIsOutsideDisplayedSlice() {
        let store = hhStore(grouping: .processes, sort: .memory)
        let sampledAt = Date(timeIntervalSince1970: 1_799_000_000)
        hhApply(store, processes: hhProcesses(), at: sampledAt)

        XCTAssertFalse(store.rows.contains { $0.id == "p-4242-777" },
                       "ranked by Memory, the small hog must be outside the displayed slice")
        let hog = hhEvaluate(store).first { $0.id == "mac.cpu.hog.p-4242-777" }
        XCTAssertNotNil(hog, "the warning must come from the full live sample, not the displayed rows")
        XCTAssertEqual(hog?.priority, .critical)
        XCTAssertEqual(hog?.title, "Runaway CPU Hog: Hog")
        XCTAssertNil(hog?.actionTitle, "a hog the display is not advertising gets no Quit")
        XCTAssertEqual(hog?.timestamp, sampledAt, "the warning carries the sample time, not evaluation time")
    }

    func testRunawayCPUWarningComesFromFullSampleInAppsGrouping() {
        let store = hhStore(grouping: .apps, sort: .memory)
        hhApply(store, processes: hhProcesses(), at: Date(timeIntervalSince1970: 1_799_000_000))

        let hog = hhEvaluate(store).first { $0.title == "Runaway CPU Hog: Hog" }
        XCTAssertNotNil(hog, "grouped by app, the hidden CPU leader must still warn")
        XCTAssertTrue(hog?.id.hasPrefix("mac.cpu.hog.a-proc:4242-") == true, "got: \(hog?.id ?? "no issue")")
        XCTAssertNil(hog?.actionTitle, "the hog group is outside the Memory-ranked slice, so no Quit")
    }

    func testRunawayCPUWarningOffersQuitForAdvertisedQuittableRow() {
        let store = hhStore(grouping: .processes, sort: .cpu)
        let sampledAt = Date(timeIntervalSince1970: 1_799_000_000)
        hhApply(store, processes: hhProcesses(), at: sampledAt)

        XCTAssertTrue(store.rows.contains { $0.id == "p-4242-777" && $0.canQuit },
                      "ranked by CPU, the hog is the advertised top row and may quit")
        let hog = hhEvaluate(store).first { $0.id == "mac.cpu.hog.p-4242-777" }
        XCTAssertEqual(hog?.actionTitle, "Quit")
        XCTAssertEqual(hog?.timestamp, sampledAt)
    }

    func testRunawayCPUWarningOffersNoQuitForProtectedAdvertisedRow() {
        // Finder is denylisted: its row is advertised but may never quit.
        let store = hhStore(grouping: .processes, sort: .cpu)
        hhApply(store, processes: hhProcesses(hogName: "Finder"), at: Date(timeIntervalSince1970: 1_799_000_000))

        let hog = hhEvaluate(store).first { $0.title == "Runaway CPU Hog: Finder" }
        XCTAssertNotNil(hog)
        XCTAssertNil(hog?.actionTitle, "a protected process gets a warning, never a Quit")
    }

    func testSwitchingToHistoryWindowKeepsLiveWarningButDropsQuit() async {
        let store = hhStore(grouping: .processes, sort: .cpu)
        let sampledAt = Date(timeIntervalSince1970: 1_799_000_000)
        hhApply(store, processes: hhProcesses(), at: sampledAt)
        XCTAssertEqual(hhEvaluate(store).first { $0.id == "mac.cpu.hog.p-4242-777" }?.actionTitle, "Quit")

        store.window = .hour
        // The window change rebuilds `rows` from history on the next
        // main-actor turn; wait until the live rows stop being advertised.
        for _ in 0..<100 where !store.rows.isEmpty {
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(store.rows.isEmpty, "the history window must stop advertising the live rows")

        let hog = hhEvaluate(store).first { $0.id == "mac.cpu.hog.p-4242-777" }
        XCTAssertNotNil(hog, "the warning is built from the live sample, so the window cannot create or remove it")
        XCTAssertNil(hog?.actionTitle, "history rows are not live, so no Quit while a history window is selected")
        XCTAssertEqual(hog?.timestamp, sampledAt, "the warning still carries the live sample time")
    }

    func testRunawayCPUWarningDisappearsWhenProcessExits() {
        let store = hhStore(grouping: .processes, sort: .cpu)
        hhApply(store, processes: hhProcesses(), at: Date(timeIntervalSince1970: 1_799_000_000))
        XCTAssertNotNil(hhEvaluate(store).first { $0.id == "mac.cpu.hog.p-4242-777" })

        // The next sample no longer contains the hog: it exited.
        let remaining = hhProcesses().filter { $0.key.pid != 4_242 }
        hhApply(store, processes: remaining, at: Date(timeIntervalSince1970: 1_799_000_060))
        XCTAssertNil(hhEvaluate(store).first { $0.category == .cpu },
                     "no live hog in the new sample, no warning")
    }

    func testMemoryPressureWarningCarriesSampleTime() {
        let store = hhStore(grouping: .processes, sort: .cpu)
        let sampledAt = Date(timeIntervalSince1970: 1_799_000_000)
        hhApply(store, processes: [], at: sampledAt, pressure: .warning)

        let issue = hhEvaluate(store).first { $0.id == "mac.memory.warning" }
        XCTAssertNotNil(issue)
        XCTAssertEqual(issue?.timestamp, sampledAt, "pressure language is tied to the sample time")
    }

    // MARK: - Quit gating (pure)

    private func hhRow(id: String, canQuit: Bool) -> HogRow {
        HogRow(
            id: id,
            keys: [ProcessKey(pid: 4_242, startTime: 777)],
            name: "Hog",
            detail: "pid 4242",
            cpuPercent: 500,
            memoryBytes: 1_000_000,
            peakMemoryBytes: nil,
            presence: nil,
            icon: nil,
            path: nil,
            isApp: false,
            isGroup: false,
            canQuit: canQuit,
            quitBlockReason: canQuit ? nil : "system process"
        )
    }

    func testQuitOfferRequiresTheExactAdvertisedRow() {
        let hog = hhRow(id: "p-4242-777", canQuit: true)

        XCTAssertTrue(FlaggedIssueEvaluator.quitOffered(for: hog, advertisedRows: [hog]),
                      "the exact advertised, quittable row may offer Quit")
        XCTAssertFalse(FlaggedIssueEvaluator.quitOffered(for: hog, advertisedRows: []),
                       "a hog outside the advertised rows gets no Quit")
        XCTAssertFalse(FlaggedIssueEvaluator.quitOffered(for: hog, advertisedRows: [hhRow(id: "p-4242-777", canQuit: false)]),
                       "an advertised row that may not quit gets no Quit")
        // The pid was recycled: same pid, new start time, different row id.
        XCTAssertFalse(FlaggedIssueEvaluator.quitOffered(for: hog, advertisedRows: [hhRow(id: "p-4242-999", canQuit: true)]),
                       "a recycled pid is a different process and must not inherit the Quit")
        // A history row is never a live row.
        XCTAssertFalse(FlaggedIssueEvaluator.quitOffered(for: hog, advertisedRows: [hhRow(id: "h-4242", canQuit: false)]),
                       "history rows never offer Quit")
    }
}
