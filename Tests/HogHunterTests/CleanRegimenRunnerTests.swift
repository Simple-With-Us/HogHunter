import XCTest
@testable import HogHunter

/// A value a sendable provider closure can write and a test can read afterwards.
private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

/// Covers the runner that makes the regimen actually happen.
///
/// The regimen was fully built and never ran: `CleanRegimenRunner` was never
/// instantiated, so the schedule it carried was never started, and nothing in
/// the app ever asked for a run.  These tests cover the decisions that decide
/// whether a run happens at all -- is it due, is it allowed to start, and does
/// it step aside when another cleaner is already working.
///
/// None of these tests scan the real disk or delete anything: every run here
/// uses a regimen with no enabled rules, which returns before the scan.
@MainActor
final class CleanRegimenRunnerTests: XCTestCase {

    private var root: URL!
    private var lockPath: URL!

    override func setUp() {
        super.setUp()
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("HogHunterRunnerTests_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        lockPath = root.appendingPathComponent(".housekeeper.lock", isDirectory: true)
    }

    override func tearDown() {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
        super.tearDown()
    }

    // MARK: - Helpers

    private func makeDefaults() -> UserDefaults {
        let suite = "hoghunter.tests.runner.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeRunner(now: Date = Date(), defaults: UserDefaults? = nil) -> CleanRegimenRunner {
        CleanRegimenRunner(
            now: { now },
            defaults: defaults ?? makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) }
        )
    }

    /// A regimen that is on but may delete nothing, so a test can run the
    /// scheduler's decisions without touching the disk.
    private func makeRegimen(enabled: Bool = true, intervalHours: Double = 4, rules: Set<String> = []) -> CleanRegimen {
        // `avoidDuringBuilds` is off so a compile running on the host cannot
        // turn these into "A build is running" skips: the order of the
        // runner's checks is the build first, the lock second.
        CleanRegimen(
            isEnabled: enabled,
            intervalHours: intervalHours,
            avoidDuringBuilds: false,
            enabledRules: rules
        )
    }

    // MARK: - Is a run due

    func testARegimenThatIsOffIsNeverDue() {
        let runner = makeRunner()
        XCTAssertFalse(runner.isDue(regimen: makeRegimen(enabled: false), lastRunAt: nil))
    }

    func testAnEnabledRegimenWithNoPreviousRunIsDue() {
        let runner = makeRunner()
        XCTAssertTrue(runner.isDue(regimen: makeRegimen(enabled: true), lastRunAt: nil))
    }

    func testAnEnabledRegimenIsNotDueUntilItsIntervalHasPassed() {
        let now = Date()
        let runner = makeRunner(now: now)
        let regimen = makeRegimen(enabled: true, intervalHours: 4)

        XCTAssertFalse(runner.isDue(regimen: regimen, lastRunAt: now.addingTimeInterval(-3 * 3600)))
        XCTAssertTrue(runner.isDue(regimen: regimen, lastRunAt: now.addingTimeInterval(-5 * 3600)))
    }

    // MARK: - Running

    func testAnOutOfRangeRegimenIsClampedRatherThanRejected() {
        // A regimen edited by hand, or written by a future build, must never
        // wedge the scheduler.  The stored values are clamped into a runnable
        // shape rather than refused, so a bad value costs a wrong number and
        // not a regimen that never runs again.
        var regimen = makeRegimen(enabled: true)
        regimen.intervalHours = 0
        regimen.targetsPerChunk = 0
        regimen.pressuredTargetsPerChunk = -5
        regimen.chunkPauseSeconds = -1

        let clamped = regimen.sanitized()
        XCTAssertTrue(clamped.isValid)
        XCTAssertEqual(clamped.intervalHours, 24)
        XCTAssertEqual(clamped.targetsPerChunk, 1)
        XCTAssertEqual(clamped.pressuredTargetsPerChunk, 1)
        XCTAssertEqual(clamped.chunkPauseSeconds, 0)
    }

    func testAnEnabledRegimenWithAnUnreachableIntervalIsStillRunnable() async {
        // The runner sanitizes before it checks, so an interval past the
        // ceiling is pulled back to it rather than stopping the regimen.
        let runner = makeRunner()
        var regimen = makeRegimen(enabled: true, intervalHours: 24 * 365)
        regimen = regimen.sanitized()
        XCTAssertEqual(regimen.intervalHours, 24 * 14)
        await runner.runNow(regimen: regimen)?.value
        XCTAssertFalse(runner.isRunning)
    }

    func testTheRunnerWaitsWhenAnotherCleanupHoldsTheLock() async {
        // The Python reclaim ticks and the in-app regimen delete the same
        // kinds of things, so they must not run at the same time.  The lock is
        // the same one the Python engine takes.
        let peer = HousekeeperLock(path: lockPath)
        XCTAssertEqual(peer.acquire(), .acquired)

        let runner = makeRunner()
        await runner.runNow(regimen: makeRegimen())?.value

        XCTAssertEqual(runner.lastRun?.skippedReason,
                       "Another cleanup is already running, so the regimen waited.")
        // The peer's lock is untouched.
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockPath.path))
        peer.release()
    }

    func testWaitingForTheLockDoesNotStartTheIntervalClock() async {
        // A run that stepped aside did not happen.  Recording it would push a
        // 24-hour regimen a whole day out for a collision that lasts minutes,
        // so the stored clock stays where it was and the next check retries.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        let lastRun = now.addingTimeInterval(-5 * 3600)
        defaults.set(lastRun, forKey: key)
        let regimen = makeRegimen(enabled: true, intervalHours: 4)

        let peer = HousekeeperLock(path: lockPath)
        XCTAssertEqual(peer.acquire(), .acquired)
        defer { peer.release() }

        let runner = makeRunner(now: now, defaults: defaults)
        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.skippedReason,
                       "Another cleanup is already running, so the regimen waited.")
        XCTAssertEqual(defaults.object(forKey: key) as? Date, lastRun,
                       "the interval's clock did not restart")
        XCTAssertTrue(runner.isDue(regimen: regimen, lastRunAt: defaults.object(forKey: key) as? Date),
                      "the run is still due, so the next check retries")
        // The panel says when the retry is, not a whole interval from now.
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(15 * 60).timeIntervalSince1970,
                       accuracy: 1)
    }

    func testAnUnavailableLockSkipsScanningAndKeepsTheRunDue() async throws {
        let blockedParent = root.appendingPathComponent("not-a-directory")
        try Data("blocked parent".utf8).write(to: blockedParent)
        let blockedLock = blockedParent.appendingPathComponent("lock", isDirectory: true)
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        let lastRun = now.addingTimeInterval(-5 * 3600)
        defaults.set(lastRun, forKey: key)
        let regimen = makeRegimen(rules: ["app-caches"])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: blockedLock) },
            scanProvider: { _ in
                XCTFail("A run without the lock must not scan")
                return CleanScanReport(categories: [], totalBytes: 0, totalSelectedBytes: 0, scannedAt: now)
            },
            cleanProvider: { _, _, _ in
                XCTFail("A run without the lock must not clean")
                return CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "The cleanup lock could not be opened or created.")
        XCTAssertEqual(runner.lastSummary, runner.lastRun?.skippedReason)
        XCTAssertEqual(defaults.object(forKey: key) as? Date, lastRun)
        XCTAssertTrue(runner.isDue(regimen: regimen, lastRunAt: defaults.object(forKey: key) as? Date))
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(15 * 60).timeIntervalSince1970,
                       accuracy: 1)
    }

    func testTheNextCheckReleasesThePreviousLockEvenWhenCleanupIsOff() async throws {
        let files = FileManager.default
        let lock = HousekeeperLock(path: lockPath)
        let guardPath = lock.guardPath
        let savedGuard = root.appendingPathComponent("saved.guard")
        let scans = LockedBox(0)
        let defaults = makeDefaults()
        let now = Date()
        let report = reportWith([cacheItem()])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in
                scans.value += 1
                if scans.value == 1 {
                    do {
                        try files.moveItem(at: guardPath, to: savedGuard)
                        try files.createDirectory(at: guardPath, withIntermediateDirectories: false)
                    } catch {
                        XCTFail("Could not block the fixture guard: \(error)")
                    }
                }
                return report
            },
            cleanProvider: { _, _, _ in
                CleanResult(bytesReclaimed: 1_000, itemsRemoved: 1, errors: [], cleanedAt: now)
            }
        )
        var regimen = makeRegimen(rules: ["app-caches"])
        regimen.createSnapshotBeforeClean = false

        await runner.runNow(regimen: regimen)?.value

        XCTAssertTrue(files.fileExists(atPath: lockPath.path))
        XCTAssertTrue(runner.waitingReason?.contains("could not be released") == true)
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 1)
        XCTAssertEqual(defaults.object(forKey: "hoghunter.cleaner.regimen.lastRunAt") as? Date, now)
        let ownerBefore = try Data(contentsOf: lock.ownerPath)

        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(scans.value, 1, "another run cannot scan until the pending release is resolved")
        XCTAssertTrue(runner.lastRun?.skippedReason?.contains("could not be released") == true)
        XCTAssertEqual(try Data(contentsOf: lock.ownerPath), ownerBefore)

        try files.removeItem(at: guardPath)
        try files.moveItem(at: savedGuard, to: guardPath)
        XCTAssertNil(runner.tick(regimen: makeRegimen(enabled: false)))

        XCTAssertNil(runner.waitingReason)
        XCTAssertFalse(files.fileExists(atPath: lockPath.path))
        XCTAssertFalse(files.fileExists(atPath: lock.ownerPath.path))
        XCTAssertEqual(scans.value, 1, "releasing a prior lock does not start another scan")

        await runner.runNow(regimen: regimen)?.value
        XCTAssertEqual(scans.value, 2)
    }

    func testARunThatFinishedStartsTheIntervalClock() async {
        // The counterpart to the runs that stepped aside: a run that cleaned
        // is a run, and the next one is a full interval out.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"])
        regimen.createSnapshotBeforeClean = false

        let item = CleanItem(
            category: .userCaches,
            title: "TestCache",
            subtitle: "~/Library/Caches/TestCache",
            url: URL(fileURLWithPath: root.appendingPathComponent("TestCache").path),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .userCaches,
                items: [item],
                totalBytes: 1_000,
                selectedBytes: 1_000,
                itemCount: 1
            )],
            totalBytes: 1_000,
            totalSelectedBytes: 1_000,
            scannedAt: now,
            tier: .standard
        )
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report },
            cleanProvider: { _, _, _ in
                CleanResult(bytesReclaimed: 1_000, itemsRemoved: 1, errors: [], cleanedAt: now)
            }
        )
        await runner.runNow(regimen: regimen)?.value

        XCTAssertNil(runner.lastRun?.skippedReason)
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 1)
        XCTAssertEqual((defaults.object(forKey: key) as? Date)?.timeIntervalSince1970 ?? 0,
                       now.timeIntervalSince1970, accuracy: 1)
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(4 * 3600).timeIntervalSince1970,
                       accuracy: 1)
    }

    func testARegimenNamingOnlyEngineRulesSaysSoAndNeverScans() async {
        // Behaviour, not list membership: what a person sees and what runs.
        let now = Date()
        let scans = LockedBox(0)
        let cleans = LockedBox(0)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in
                scans.value += 1
                return CleanScanReport(categories: [], totalBytes: 0, totalSelectedBytes: 0, scannedAt: now)
            },
            cleanProvider: { _, _, _ in
                cleans.value += 1
                return CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )
        let regimen = makeRegimen(enabled: true, intervalHours: 4,
                                  rules: ["stale-build-output", "duplicate-sim-runtimes", "tool-versions", "xcode-scratch"])
        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertEqual(scans.value, 0, "the walk is the expensive part, and there is nothing to find")
        XCTAssertEqual(cleans.value, 0)
    }

    func testAnUnattendedRunNeverHandsTheTrashToTheCleaner() async {
        // The regression for neverEmptyTrash, end to end.  The scan is scripted
        // to offer a selected Trash item beside a selected cache, as a real
        // scan would if the category were ever scanned, and the run uses the
        // default rules a person gets by turning the regimen on.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: CleanRegimen.defaultRules)
        regimen.createSnapshotBeforeClean = false
        func item(_ category: CleanCategory, _ title: String) -> CleanItem {
            CleanItem(category: category, title: title, subtitle: title,
                      url: URL(fileURLWithPath: "/tmp/hoghunter-regimen-\(title)"),
                      bytes: 10, fileCount: 1, lastModified: nil, isSelected: true, detail: nil)
        }
        func group(_ row: CleanItem) -> CleanCategoryReport {
            CleanCategoryReport(category: row.category, items: [row], totalBytes: 10,
                                selectedBytes: 10, itemCount: 1)
        }
        let report = CleanScanReport(
            categories: [group(item(.trash, "trash")), group(item(.userCaches, "cache"))],
            totalBytes: 20,
            totalSelectedBytes: 20,
            scannedAt: now,
            tier: .standard
        )
        let cleaned = LockedBox<[CleanItem]>([])
        let scanned = LockedBox<Set<String>>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { exclusions in
                scanned.value = exclusions.excludedCategories
                return report
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: 10, itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(cleaned.value.map(\.title), ["cache"], "the Trash must never reach the cleaner")
        XCTAssertTrue(scanned.value.contains(CleanCategory.trash.rawValue),
                      "a regimen does not even scan the Trash")
    }

    func testNoOpRunsDoNotStartTheIntervalClock() async {
        // A run that cleaned nothing because there was nothing to do -- no
        // enabled rules, or nothing matching them -- did not happen.
        // Recording it would push a 24-hour regimen a whole day out for a
        // no-op, so the stored clock stays where it was and the next check
        // retries instead of waiting a full interval.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        let lastRun = now.addingTimeInterval(-5 * 3600)
        defaults.set(lastRun, forKey: key)

        // No enabled rules: returns before the scan.
        let emptyRunner = makeRunner(now: now, defaults: defaults)
        await emptyRunner.runNow(regimen: makeRegimen(enabled: true, intervalHours: 4))?.value

        XCTAssertEqual(emptyRunner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertEqual(defaults.object(forKey: key) as? Date, lastRun,
                       "an empty-rules run did not happen")
        XCTAssertTrue(emptyRunner.isDue(
            regimen: makeRegimen(enabled: true, intervalHours: 4),
            lastRunAt: defaults.object(forKey: key) as? Date),
                      "the run is still due, so the next check retries")
        XCTAssertEqual(emptyRunner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(15 * 60).timeIntervalSince1970,
                       accuracy: 1)

        // Rules enabled but nothing matched: the scan ran, nothing applied.
        let item = CleanItem(
            category: .logsAndDiagnostics,
            title: "TestLog",
            subtitle: "~/Library/Logs/TestLog",
            url: URL(fileURLWithPath: root.appendingPathComponent("TestLog").path),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .logsAndDiagnostics,
                items: [item],
                totalBytes: 1_000,
                selectedBytes: 1_000,
                itemCount: 1
            )],
            totalBytes: 1_000,
            totalSelectedBytes: 1_000,
            scannedAt: now,
            tier: .standard
        )
        let mismatchRunner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report }
        )
        await mismatchRunner.runNow(
            regimen: makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"]))?.value

        XCTAssertEqual(mismatchRunner.lastRun?.skippedReason, "Nothing matched the enabled rules.")
        XCTAssertEqual(defaults.object(forKey: key) as? Date, lastRun,
                       "a no-match run did not happen")
        XCTAssertTrue(mismatchRunner.isDue(
            regimen: makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"]),
            lastRunAt: defaults.object(forKey: key) as? Date),
                      "the run is still due, so the next check retries")
    }

    func testACancelledRunDoesNotStartTheIntervalClock() async {
        // The app is quitting or the schedule was stopped: the run did not
        // finish, so the next launch finds it still due.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let defaults = makeDefaults()
        let runner = makeRunner(defaults: defaults)

        let task = runner.runNow(regimen: makeRegimen(enabled: true, intervalHours: 4))
        task?.cancel()
        await task?.value

        XCTAssertNil(defaults.object(forKey: key), "a cancelled run is not a completed one")
        XCTAssertFalse(runner.isRunning)
    }

    func testTheRunnerTakesTheHousekeeperLockAndGivesItBack() async {
        // A stale lock from a process that died.  If the runner takes it, it
        // removes it on the way out; if it does not, the directory survives.
        try? FileManager.default.createDirectory(at: lockPath, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-(HousekeeperLock.defaultStaleMinutes + 5) * 60)
        try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: lockPath.path)

        let runner = makeRunner()
        await runner.runNow(regimen: makeRegimen())?.value

        XCTAssertFalse(FileManager.default.fileExists(atPath: lockPath.path),
                       "the runner took the lock and released it")
    }

    func testARegimenWithNoRulesReclaimsNothingAndSaysSo() async {
        let runner = makeRunner()
        await runner.runNow(regimen: makeRegimen(enabled: true, rules: []))?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 0)
        XCTAssertEqual(runner.lastRun?.bytesReclaimed, 0)
        XCTAssertFalse(runner.isRunning)
    }

    func testTwoRunsDoNotOverlap() async {
        let runner = makeRunner()
        let first = runner.runNow(regimen: makeRegimen())
        XCTAssertNotNil(first)

        // A second run while the first is in flight is refused rather than
        // queued, so two regimens cannot reclaim over each other.
        XCTAssertNil(runner.runNow(regimen: makeRegimen()))
        await first?.value
    }

    // MARK: - Scheduling

    func testTurningTheRegimenOnSchedulesItOneIntervalOut() {
        // The owner flips the switch; the first run is one interval out, not
        // a clean the instant the switch flips.
        let now = Date()
        let runner = makeRunner(now: now)
        runner.scheduleFromNow(regimen: makeRegimen(enabled: true, intervalHours: 4))

        let expected = now.addingTimeInterval(4 * 3600).timeIntervalSince1970
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0, expected, accuracy: 1)

        // And a run that was just scheduled is not due yet.
        XCTAssertFalse(runner.isDue(regimen: makeRegimen(enabled: true, intervalHours: 4), lastRunAt: now))
    }

    func testARegimenThatIsOffHasNoNextRun() {
        let runner = makeRunner()
        runner.scheduleFromNow(regimen: makeRegimen(enabled: false))
        XCTAssertNil(runner.nextRunDate)

        runner.refreshSchedule(regimen: makeRegimen(enabled: false))
        XCTAssertNil(runner.nextRunDate)
    }

    func testRefreshingTheScheduleKeepsTheStoredClock() {
        let now = Date()
        let runner = makeRunner(now: now)
        runner.scheduleFromNow(regimen: makeRegimen(enabled: true, intervalHours: 12))
        let first = runner.nextRunDate

        // The clock does not move when the schedule is merely re-read.
        runner.refreshSchedule(regimen: makeRegimen(enabled: true, intervalHours: 12))
        XCTAssertEqual(runner.nextRunDate, first)
    }

    // MARK: - The regimen's own conditions

    func testAScheduledRunWaitsUntilTheMacHasBeenIdleLongEnough() {
        var regimen = makeRegimen(enabled: true)
        regimen.requireIdleMinutes = 30

        XCTAssertEqual(
            CleanRegimenRunner.scheduleBlocker(regimen: regimen, idleSeconds: 5 * 60, panelOpen: false),
            "Waiting for the Mac to be idle."
        )
        XCTAssertNil(
            CleanRegimenRunner.scheduleBlocker(regimen: regimen, idleSeconds: 31 * 60, panelOpen: false)
        )
    }

    func testTheSchedulerHoldsADueRunThatIsNotIdleEnough() {
        // `scheduleBlocker` is only half of the gate: the other half is that
        // `tick()` asks it.  Take that call out and every other test here
        // stays green while files are deleted on a Mac someone is using.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 60 }
        )

        let task = runner.tick(regimen: regimen)

        XCTAssertNil(task, "no run was started")
        XCTAssertNil(runner.lastRun)
        XCTAssertFalse(runner.isRunning)
        XCTAssertNil(defaults.object(forKey: key), "a held run records nothing")
        XCTAssertEqual(runner.waitingReason, "Waiting for the Mac to be idle.")
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(15 * 60).timeIntervalSince1970,
                       accuracy: 1)
    }

    func testTheSchedulerStartsADueRunOnceTheMacIsIdleAndClearsTheHold() async {
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        var idle: TimeInterval = 60
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { idle }
        )

        runner.tick(regimen: regimen)
        XCTAssertEqual(runner.waitingReason, "Waiting for the Mac to be idle.")

        idle = 31 * 60
        await runner.tick(regimen: regimen)?.value

        XCTAssertNil(runner.waitingReason, "a run that starts is no longer waiting")
        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
    }

    // MARK: - The overdue override

    func testAnOverdueRunStartsEvenWhenTheMacIsNeverIdle() async {
        // The regression for the never-idle Mac:  the regimen was enabled,
        // due for days, and "Waiting for the Mac to be idle." stood forever
        // because fleet work keeps the machine busy around the clock.  A run
        // owed long enough starts anyway;  with no rules enabled it records
        // its skip without touching a single file, which keeps this test off
        // the real disk.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        // Due seven hours ago:  the interval put the run at now - 7h.
        defaults.set(now.addingTimeInterval(-11 * 3600), forKey: key)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )

        let task = runner.tick(regimen: regimen)

        XCTAssertNotNil(task, "an overdue run starts despite the idle gate")
        await task?.value
        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertNil(runner.waitingReason)
        // A skipped no-op does not own the interval's clock, so the stored
        // time stays where it was and the next check retries.
        XCTAssertEqual((defaults.object(forKey: key) as? Date)?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(-11 * 3600).timeIntervalSince1970, accuracy: 1)
    }

    func testADueRunInsideTheOverrideWindowStillWaitsAndSaysWhenItEnds() {
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        // Due one hour ago -- still held, and the override is five hours out.
        defaults.set(now.addingTimeInterval(-5 * 3600), forKey: key)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )

        let task = runner.tick(regimen: regimen)

        XCTAssertNil(task, "a run inside the override window keeps waiting")
        XCTAssertTrue(runner.waitingReason?.contains("starts anyway") ?? false)
        XCTAssertEqual((defaults.object(forKey: key) as? Date)?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(-5 * 3600).timeIntervalSince1970, accuracy: 1,
                       "a held run leaves the stored clock where it was")
    }

    func testTheOverdueOverrideNeverBreaksRequireUserPresent() {
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireUserPresent = true
        defaults.set(now.addingTimeInterval(-48 * 3600), forKey: key)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )
        runner.presenceProvider = { false }

        let task = runner.tick(regimen: regimen)

        XCTAssertNil(task, "a panel hold is an instruction, and overdue never outranks it")
        XCTAssertEqual(runner.waitingReason, "Waiting for the panel to be open.")
        XCTAssertEqual((defaults.object(forKey: key) as? Date)?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(-48 * 3600).timeIntervalSince1970, accuracy: 1,
                       "a held run leaves the stored clock where it was")
    }

    func testAnOverdueRunCleansInSmallChunks() async {
        // The override is a promise about shape, not scope:  the same rules,
        // smaller bursts, because the person the idle gate protects is there.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"])
        regimen.requireIdleMinutes = 30
        regimen.pressuredTargetsPerChunk = 2
        regimen.createSnapshotBeforeClean = false
        regimen.chunkPauseSeconds = 0
        regimen.pressuredChunkPauseSeconds = 0
        let defaults = makeDefaults()
        defaults.set(now.addingTimeInterval(-11 * 3600), forKey: "hoghunter.cleaner.regimen.lastRunAt")
        let item = CleanItem(
            category: .userCaches,
            title: "TestCache",
            subtitle: "~/Library/Caches/TestCache",
            url: URL(fileURLWithPath: "/tmp/hoghunter-regimen-overdue-cache"),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .userCaches,
                items: [item, item, item],
                totalBytes: 3_000,
                selectedBytes: 3_000,
                itemCount: 3
            )],
            totalBytes: 3_000,
            totalSelectedBytes: 3_000,
            scannedAt: now,
            tier: .standard
        )
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 },
            scanProvider: { _ in report },
            cleanProvider: { items, _, _ in
                CleanResult(bytesReclaimed: UInt64(items.count) * 1_000,
                            itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.tick(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.chunkSize, 2, "an overdue run uses the pressured chunk")
        XCTAssertEqual(runner.lastRun?.pressureLabel, "Busy (Overdue)")
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 3)
    }

    // MARK: - The Trash valve

    private func trashItem() -> CleanItem {
        CleanItem(
            category: .trash,
            title: "TrashItem",
            subtitle: "~/.Trash/TrashItem",
            url: URL(fileURLWithPath: "/tmp/hoghunter-trash-valve-item"),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
    }

    private func cacheItem() -> CleanItem {
        CleanItem(
            category: .userCaches,
            title: "CacheItem",
            subtitle: "~/Library/Caches/CacheItem",
            url: URL(fileURLWithPath: "/tmp/hoghunter-trash-valve-cache"),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
    }

    private func reportWith(_ items: [CleanItem]) -> CleanScanReport {
        let groups = Dictionary(grouping: items, by: \.category)
        let categories = groups.map { category, rows in
            CleanCategoryReport(
                category: category,
                items: rows,
                totalBytes: rows.reduce(0) { $0 + $1.bytes },
                selectedBytes: rows.reduce(0) { $0 + $1.bytes },
                itemCount: rows.count
            )
        }
        return CleanScanReport(
            categories: categories,
            totalBytes: items.reduce(0) { $0 + $1.bytes },
            totalSelectedBytes: items.reduce(0) { $0 + $1.bytes },
            scannedAt: Date(),
            tier: .standard
        )
    }

    func testTrashValveIsOffByDefaultAndDecodesTolerantly() throws {
        // A blob written before the valve existed must decode with the valve
        // off:  an unattended empty of the Trash can never arrive by upgrade.
        let old = try JSONDecoder().decode(CleanRegimen.self, from: Data("{\"isEnabled\":true,\"intervalHours\":24}".utf8))
        XCTAssertNil(old.emptyTrashBelowGB)

        let on = try JSONDecoder().decode(CleanRegimen.self, from: Data("{\"isEnabled\":true,\"intervalHours\":24,\"emptyTrashBelowGB\":25}".utf8))
        XCTAssertEqual(on.emptyTrashBelowGB, 25)
    }

    func testTrashValveSanitizesNonsenseIntoOff() {
        var regimen = CleanRegimen()
        regimen.emptyTrashBelowGB = -5
        XCTAssertNil(regimen.sanitized().emptyTrashBelowGB)

        regimen.emptyTrashBelowGB = .nan
        XCTAssertNil(regimen.sanitized().emptyTrashBelowGB)

        regimen.emptyTrashBelowGB = 0.5
        XCTAssertEqual(regimen.sanitized().emptyTrashBelowGB, 1,
                       "a finite line below the floor clamps up to the floor")

        regimen.emptyTrashBelowGB = 25
        XCTAssertEqual(regimen.sanitized().emptyTrashBelowGB, 25)
    }

    func testTheTrashValveOpensOnlyBelowItsLine() {
        var regimen = CleanRegimen()
        XCTAssertFalse(CleanRegimenRunner.trashValveOpen(
            regimen: regimen,
            pressure: CleanPressure(diskFreeGB: 5, swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)),
            "no configured line, no valve, whatever the disk reads")

        regimen.emptyTrashBelowGB = 25
        XCTAssertTrue(CleanRegimenRunner.trashValveOpen(
            regimen: regimen,
            pressure: CleanPressure(diskFreeGB: 25, swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)),
            "at the line the valve is open")
        XCTAssertFalse(CleanRegimenRunner.trashValveOpen(
            regimen: regimen,
            pressure: CleanPressure(diskFreeGB: 25.5, swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)))
        // An unmeasured disk is a closed valve even at a reading of zero:
        // a failed query reads 0, and 0 is not evidence the disk is full.
        XCTAssertFalse(CleanRegimenRunner.trashValveOpen(
            regimen: regimen,
            pressure: CleanPressure(diskFreeGB: 0, diskFreeKnown: false,
                                    swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)))
        // A measured zero -- the disk genuinely full -- opens the valve.
        XCTAssertTrue(CleanRegimenRunner.trashValveOpen(
            regimen: regimen,
            pressure: CleanPressure(diskFreeGB: 0, swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)))
    }

    func testAnOpenValveEmptiesTheTrashEvenWithNoRules() async {
        // The regression for the valve:  `CleanCategory.trash` answers to no
        // rule, so a valve implemented as a rule selection would clean
        // nothing.  The scan is scripted with a selected Trash item beside a
        // selected cache;  the valve alone is on and its line is far above
        // any real free-space reading, so the run must empty the Trash and
        // nothing else.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: [])
        regimen.emptyTrashBelowGB = 10_000
        regimen.createSnapshotBeforeClean = false
        regimen.chunkPauseSeconds = 0
        regimen.pressuredChunkPauseSeconds = 0
        let cleaned = LockedBox<[CleanItem]>([])
        let scanned = LockedBox<Set<String>>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { exclusions in
                scanned.value = exclusions.excludedCategories
                return self.reportWith([self.trashItem(), self.cacheItem()])
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: UInt64(items.count) * 1_000,
                                   itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen, scheduled: true)?.value

        XCTAssertNil(runner.lastRun?.skippedReason)
        XCTAssertEqual(cleaned.value.map(\.title), ["TrashItem"],
                       "the valve cleans the Trash and never the rule-less rest")
        XCTAssertFalse(scanned.value.contains(CleanCategory.trash.rawValue),
                       "an open valve scans the Trash instead of excluding it")
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 1)
    }

    func testAClosedValveLeavesTheTrashUnselected() async {
        // A configured valve above its line is shut:  the run keeps the
        // standing behavior -- the Trash is neither scanned nor cleaned --
        // even though the owner turned the valve on in Settings.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"])
        regimen.emptyTrashBelowGB = 1
        regimen.createSnapshotBeforeClean = false
        let cleaned = LockedBox<[CleanItem]>([])
        let scanned = LockedBox<Set<String>>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { exclusions in
                scanned.value = exclusions.excludedCategories
                return self.reportWith([self.trashItem(), self.cacheItem()])
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: UInt64(items.count) * 1_000,
                                   itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen, scheduled: true)?.value

        XCTAssertEqual(cleaned.value.map(\.title), ["CacheItem"])
        XCTAssertTrue(scanned.value.contains(CleanCategory.trash.rawValue),
                      "a shut valve keeps the Trash out of the scan")
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 1)
    }

    func testManualRunNowNeverOpensTheValve() async {
        // The valve is the schedule's permanence, not a button's:  Run Now
        // reclaims what the panel offered, and never wipes the Trash on the
        // side.  The same open-valve regimen a scheduled run would honor
        // does nothing here.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: [])
        regimen.emptyTrashBelowGB = 10_000
        let cleaned = LockedBox<[CleanItem]>([])
        let scanned = LockedBox<Set<String>>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { exclusions in
                scanned.value = exclusions.excludedCategories
                return self.reportWith([self.trashItem(), self.cacheItem()])
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: UInt64(items.count) * 1_000,
                                   itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertTrue(cleaned.value.isEmpty, "a button press never carries the valve")
        XCTAssertTrue(scanned.value.isEmpty, "a skipped run never walks the disk")
    }

    func testAClocklessRegimenMarksItsFirstHoldAndThenBecomesOverdue() async {
        // A blob enabled without a stored last-run time is due the moment it
        // is first seen, and the idle gate would hold it forever at "zero
        // overdue".  The first hold marks the moment;  hours measure against
        // it, so the override can arrive.
        let key = "hoghunter.cleaner.regimen.dueSince"
        let now = Date()
        let defaults = makeDefaults()
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )
        let regimen = makeRegimen(enabled: true, intervalHours: 4)

        XCTAssertNil(runner.tick(regimen: regimen), "a just-due run still waits")
        let marked = defaults.object(forKey: key) as? Date
        XCTAssertNotNil(marked, "the first hold marks when the run became due")

        // Seven hours past the marked moment:  the override opens.
        defaults.set(now.addingTimeInterval(-7 * 3600), forKey: key)
        let task = runner.tick(regimen: regimen)
        XCTAssertNotNil(task, "hours against the marked moment open the override")
        await task?.value
        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
    }

    func testAnExcludedTrashCategoryKeepsTheValveShut() async {
        // An explicit exclusion outranks the valve:  the run neither walks
        // the Trash nor pretends the valve emptied it.
        let now = Date()
        let defaults = makeDefaults()
        defaults.set(now.addingTimeInterval(-11 * 3600),
                     forKey: "hoghunter.cleaner.regimen.lastRunAt")
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: [])
        regimen.emptyTrashBelowGB = 10_000
        regimen.requireIdleMinutes = 30
        let cleaned = LockedBox<[CleanItem]>([])
        let scanned = LockedBox<Set<String>>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 },
            scanProvider: { exclusions in
                scanned.value = exclusions.excludedCategories
                return self.reportWith([self.trashItem(), self.cacheItem()])
            },
            exclusionsProvider: {
                CleanerExclusions(excludedCategories: [CleanCategory.trash.rawValue],
                                  excludedPaths: [])
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: UInt64(items.count) * 1_000,
                                   itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        let task = runner.tick(regimen: regimen)
        XCTAssertNotNil(task, "an overdue scheduled run starts")
        await task?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertTrue(cleaned.value.isEmpty, "the owner's exclusion keeps the Trash")
        XCTAssertTrue(scanned.value.isEmpty,
                      "a run the valve cannot serve never walks the disk at all")
    }

    // MARK: - Snapshot rule reachability

    private func snapshotItem(selected: Bool = false) -> CleanItem {
        CleanItem(category: .apfsSnapshots, title: "SnapshotRow", subtitle: "Time Machine Local Snapshot",
                  url: URL(fileURLWithPath: "/.snapshots/com.apple.TimeMachine.2026-11-17-010000.local"),
                  bytes: 1_000, fileCount: 1, lastModified: nil, isSelected: selected, detail: nil)
    }

    func testTheSnapshotsRuleCleansUnselectedSnapshotRows() async {
        // Thinning is one volume-wide tmutil call, so a snapshot row's
        // pre-check state is the panel's don't-pre-check default, not a
        // per-item verdict.  With the rule on, the unselected row a real
        // scan produces must still reach the cleaner -- otherwise the rule
        // stays a dead switch below the defaults and exclusions gates that
        // were its first two.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["snapshots"])
        regimen.createSnapshotBeforeClean = false
        let cleaned = LockedBox<[CleanItem]>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in self.reportWith([self.snapshotItem()]) },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: 1_000, itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen, scheduled: true)?.value

        XCTAssertEqual(cleaned.value.map(\.title), ["SnapshotRow"])
        XCTAssertEqual(runner.lastRun?.itemsRemoved, 1)
        XCTAssertNil(runner.lastRun?.skippedReason)
    }

    func testSnapshotRowsStayOutWithoutTheSnapshotsRule() async {
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches"])
        regimen.createSnapshotBeforeClean = false
        let cleaned = LockedBox<[CleanItem]>([])
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in self.reportWith([self.snapshotItem(), self.cacheItem()]) },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: 1_000, itemsRemoved: items.count, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen, scheduled: true)?.value

        XCTAssertEqual(cleaned.value.map(\.title), ["CacheItem"],
                       "snapshot rows ride only on their own rule")
    }

    func testAStoredSnapshotExclusionOutranksTheSnapshotsRule() async {
        // Unlike the Trash valve, the snapshots lift never removes the
        // owner's exclusion from the scan: an excluded category's rows
        // never reach the run, so there is nothing to thin.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["snapshots"])
        regimen.createSnapshotBeforeClean = false
        let cleaned = LockedBox<[CleanItem]>([])
        let sawExclusion = LockedBox<Bool>(false)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { exclusions in
                sawExclusion.value = exclusions.isCategoryExcluded(.apfsSnapshots)
                return self.reportWith([])
            },
            exclusionsProvider: {
                CleanerExclusions(excludedCategories: [CleanCategory.apfsSnapshots.rawValue],
                                  excludedPaths: [])
            },
            cleanProvider: { items, _, _ in
                cleaned.value += items
                return CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )

        await runner.runNow(regimen: regimen, scheduled: true)?.value

        XCTAssertTrue(sawExclusion.value, "the stored exclusion must survive into the scan")
        XCTAssertTrue(cleaned.value.isEmpty)
    }

    func testUnknownFreeSpaceClosesTheExpensiveTier() {
        // The disk-band contract:  an unmeasured disk has no band and opens
        // no bulk delete, whatever zero would read as.
        let unknown = CleanPressure(diskFreeGB: 0, diskFreeKnown: false,
                                    swapUsedPercent: 0, load1: 0,
                                    cpuIdlePercent: nil, kernelTaskPercent: nil)
        XCTAssertEqual(unknown.diskBand, "unknown")
        XCTAssertFalse(unknown.allowsExpensiveTier(regimen: CleanRegimen()))
    }

    func testRunNowAndANewScheduleClearAHold() async {
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        let runner = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )

        runner.tick(regimen: regimen)
        XCTAssertNotNil(runner.waitingReason)
        await runner.runNow(regimen: regimen)?.value
        XCTAssertNil(runner.waitingReason)

        // A fresh runner, because the run above started the interval's clock
        // and a clock that is running has nothing due to hold.
        let other = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )
        other.tick(regimen: regimen)
        XCTAssertNotNil(other.waitingReason)
        other.scheduleFromNow(regimen: regimen)
        XCTAssertNil(other.waitingReason)
    }

    func testAFailedRunThatRemovedNothingSaysWhatWentWrong() {
        // The summary used to fall back to "No reclaimable items." for a run
        // that stopped on an error, which reads as a clean no-op.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.errors = ["APFS snapshot failed.  Nothing was deleted."]
        runner.finish(result, regimen: makeRegimen())
        XCTAssertEqual(runner.lastSummary, "1 item could not be removed.")
        XCTAssertEqual(runner.lastError, "APFS snapshot failed.  Nothing was deleted.")
    }

    func testThePanelSummaryNeverShowsAPath() {
        // A safety check that failed names the path it refused to delete.
        // The panel is the one surface a screenshot can leave the machine on,
        // so the summary carries a count and the raw text stays in
        // `lastError`, which no view shows.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.errors = ["Safety check failed for path: /Users/jay/Library/Caches/SomeCache"]
        runner.finish(result, regimen: makeRegimen())

        let summary = runner.lastSummary ?? ""
        XCTAssertFalse(summary.contains("/Users/jay"), "the panel must not name a path")
        XCTAssertFalse(summary.contains("Caches"), "the panel must not name the path at all")
        XCTAssertEqual(summary, "1 item could not be removed.")
        XCTAssertEqual(runner.lastError,
                       "Safety check failed for path: /Users/jay/Library/Caches/SomeCache")
    }

    func testTheSummaryCountsEverythingThatCouldNotBeRemoved() {
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.errors = ["first", "second", "third"]
        runner.finish(result, regimen: makeRegimen())

        XCTAssertEqual(runner.lastSummary, "3 items could not be removed.")
        XCTAssertEqual(runner.lastError, "first")
    }

    func testAFailedSnapshotDoesNotStartTheIntervalClock() async {
        // A missing rollback point is a failed safety gate.  The run did not
        // happen, so it must not start the interval's clock -- the next
        // cleanup would wait a whole interval over a snapshot that could not
        // be taken -- and the panel has to say why it stopped.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let gateKey = "hoghunter.cleaner.regimen.lastGateFailureAt"
        let now = Date()
        let defaults = makeDefaults()
        let regimen = makeRegimen(enabled: true, intervalHours: 24, rules: ["app-caches"])

        let item = CleanItem(
            category: .userCaches,
            title: "TestCache",
            subtitle: "~/Library/Caches/TestCache",
            url: URL(fileURLWithPath: root.appendingPathComponent("TestCache").path),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .userCaches,
                items: [item],
                totalBytes: 1_000,
                selectedBytes: 1_000,
                itemCount: 1
            )],
            totalBytes: 1_000,
            totalSelectedBytes: 1_000,
            scannedAt: now,
            tier: .standard
        )

        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report },
            cleanProvider: { _, _, _ in
                CleanResult(
                    bytesReclaimed: 0,
                    itemsRemoved: 0,
                    errors: ["\(DiskCleaner.snapshotFailedPrefix)  Nothing was deleted."],
                    cleanedAt: now
                )
            }
        )

        await runner.runNow(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.skippedReason,
                       "The cleanup snapshot could not be created, so the regimen did not run.")
        XCTAssertNil(defaults.object(forKey: key),
                     "a run that stopped for a missing snapshot did not happen")
        XCTAssertNotNil(defaults.object(forKey: gateKey),
                        "the failed gate is remembered as its own state")
        XCTAssertEqual(runner.lastSummary,
                       "The cleanup snapshot could not be created, so the regimen did not run.")
    }

    func testAFailedSnapshotBacksOffInsteadOfScanningEveryCheck() async {
        // The gate trips after the disk scan, so a failure that persists
        // would repeat a full scan every fifteen minutes.  The gate backs
        // off for an hour instead, and the run is due again afterwards, so a
        // transient failure still clears without a whole interval of waiting.
        let gateKey = "hoghunter.cleaner.regimen.lastGateFailureAt"
        let now = Date()
        let defaults = makeDefaults()
        let regimen = makeRegimen(enabled: true, intervalHours: 24, rules: ["app-caches"])

        let item = CleanItem(
            category: .userCaches,
            title: "TestCache",
            subtitle: "~/Library/Caches/TestCache",
            url: URL(fileURLWithPath: root.appendingPathComponent("TestCache").path),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .userCaches,
                items: [item],
                totalBytes: 1_000,
                selectedBytes: 1_000,
                itemCount: 1
            )],
            totalBytes: 1_000,
            totalSelectedBytes: 1_000,
            scannedAt: now,
            tier: .standard
        )

        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report },
            cleanProvider: { _, _, _ in
                CleanResult(
                    bytesReclaimed: 0,
                    itemsRemoved: 0,
                    errors: ["\(DiskCleaner.snapshotFailedPrefix)  Nothing was deleted."],
                    cleanedAt: now
                )
            }
        )

        await runner.runNow(regimen: regimen)?.value
        XCTAssertNotNil(defaults.object(forKey: gateKey))

        // The run is held for the backoff, so the next check does not scan.
        XCTAssertFalse(runner.isDue(regimen: regimen, lastRunAt: nil),
                       "the failed gate holds the run back")
        runner.tick(regimen: regimen)
        XCTAssertEqual(runner.waitingReason,
                       "The last run could not take a safety snapshot, so it will try again later.")
        XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(CleanRegimenRunner.gateBackoff).timeIntervalSince1970,
                       accuracy: 1)

        // After the backoff the run is due again, so the blocker clearing is
        // enough to get the cleaner running again.
        let later = CleanRegimenRunner(
            now: { now.addingTimeInterval(CleanRegimenRunner.gateBackoff + 60) },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report },
            cleanProvider: { _, _, _ in
                CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )
        XCTAssertTrue(later.isDue(regimen: regimen, lastRunAt: nil),
                      "the run is due again once the backoff is over")
    }

    func testAPartialRunSaysWhatCouldNotBeRemoved() {
        // Some items went and some did not.  A panel that shows only the
        // success reads as a clean run, and the failures are invisible.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.itemsRemoved = 12
        result.bytesReclaimed = 1_048_576
        result.errors = ["Safety check failed for path: /Users/jay/Library/Caches/SomeCache"]
        runner.finish(result, regimen: makeRegimen())

        XCTAssertEqual(runner.lastSummary,
                       "Moved or removed 1 MB from 12 items (estimated).\u{00A0} 1 item could not be removed.")
        XCTAssertFalse((runner.lastSummary ?? "").contains("/Users/jay"),
                       "the panel must not name a path")
    }

    func testACancelledRunDoesNotClaimAnItemCouldNotBeRemoved() {
        // A cancelled run records "Cleanup cancelled" as an error, but
        // nothing was refused.  The panel must not say an item failed.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.cancelled = true
        result.errors = ["Cleanup cancelled"]
        runner.finish(result, regimen: makeRegimen())

        XCTAssertEqual(runner.lastSummary, "The cleanup was stopped before it finished.")
    }

    func testACancelledRunStillSaysWhatCouldNotBeRemoved() {
        // A stop does not undo a failure that happened before it.  The
        // cancelled sentinel is not a failure, but a safety check that refused
        // a path is one, and hiding it behind the stop loses it.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.cancelled = true
        result.errors = [
            DiskCleaner.cancelledMessage,
            "Safety check failed for path: /Users/jay/Library/Caches/SomeCache"
        ]
        runner.finish(result, regimen: makeRegimen())

        XCTAssertEqual(runner.lastSummary,
                       "The cleanup was stopped before it finished.\u{00A0} 1 item could not be removed.")
        XCTAssertFalse((runner.lastSummary ?? "").contains("/Users/jay"),
                       "the panel must not name a path")
    }

    func testASkippedRunThatRemovedItemsSaysSo() {
        // The snapshot gate fails AFTER the engine thinned local snapshots, so
        // a run can remove something and skip at the same time.  A panel that
        // shows only the skip reason claims the regimen did nothing while it
        // was deleting, and the reclaim count is nowhere to be seen.
        let runner = makeRunner()
        var result = RegimenRun(startedAt: Date())
        result.itemsRemoved = 3
        result.bytesReclaimed = 1_048_576
        result.skippedReason = "The cleanup snapshot could not be created, so the rest of the regimen did not run."
        runner.finish(result, regimen: makeRegimen())

        XCTAssertEqual(
            runner.lastSummary,
            "Moved or removed 1 MB from 3 items (estimated).\u{00A0} The cleanup snapshot could not be created, so the rest of the regimen did not run."
        )
    }

    func testAFailedGatePublishesTheBackoffNotTheCheckInterval() async throws {
        // The gate holds the run back for an hour.  Publishing the fifteen
        // minute check interval would advertise a run that cannot happen for
        // three quarters of an hour, and nothing would explain the delay.
        let gateKey = "hoghunter.cleaner.regimen.lastGateFailureAt"
        let now = Date()
        let defaults = makeDefaults()
        let regimen = makeRegimen(enabled: true, intervalHours: 24, rules: ["app-caches"])

        let item = CleanItem(
            category: .userCaches,
            title: "TestCache",
            subtitle: "~/Library/Caches/TestCache",
            url: URL(fileURLWithPath: root.appendingPathComponent("TestCache").path),
            bytes: 1_000,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let report = CleanScanReport(
            categories: [CleanCategoryReport(
                category: .userCaches,
                items: [item],
                totalBytes: 1_000,
                selectedBytes: 1_000,
                itemCount: 1
            )],
            totalBytes: 1_000,
            totalSelectedBytes: 1_000,
            scannedAt: now,
            tier: .standard
        )

        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in report },
            cleanProvider: { _, _, _ in
                CleanResult(
                    bytesReclaimed: 0,
                    itemsRemoved: 0,
                    errors: ["\(DiskCleaner.snapshotFailedPrefix)  Nothing was deleted."],
                    cleanedAt: now
                )
            }
        )

        await runner.runNow(regimen: regimen)?.value

        let next = try XCTUnwrap(runner.nextRunDate)
        XCTAssertEqual(next, now.addingTimeInterval(60 * 60),
                       "the published next run must be the gate's backoff, not the check interval")
        XCTAssertNotNil(defaults.object(forKey: gateKey))
    }

    func testAPastIntervalDoesNotPublishAPastNextRun() throws {
        // The gate failure never writes the completed-run clock, so the
        // interval next-run is computed from the last SUCCESSFUL run and is
        // already in the past for every run that was due.  Publishing the
        // earlier of the two shows a time that has gone by for the whole
        // backoff.
        let now = Date()
        let defaults = makeDefaults()
        defaults.set(now.addingTimeInterval(-600), forKey: "hoghunter.cleaner.regimen.lastGateFailureAt")
        defaults.set(now.addingTimeInterval(-24 * 3600), forKey: "hoghunter.cleaner.regimen.lastRunAt")

        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) }
        )
        runner.tick(regimen: makeRegimen(enabled: true, intervalHours: 24))

        let next = try XCTUnwrap(runner.nextRunDate)
        XCTAssertGreaterThan(next, now,
                             "the published next run must not be a time that has already passed")
        XCTAssertEqual(next, now.addingTimeInterval(60 * 60 - 600),
                       "the gate backoff is what holds the run")
    }

    func testAFinishedRunClearsTheHold() {
        // "Waiting..." beside a finished run says cleanup is still blocked
        // when it is not.  A finished run clears the hold wherever it ended.
        let runner = makeRunner()
        var regimen = makeRegimen(enabled: true)
        regimen.requireIdleMinutes = 30
        let waiting = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )
        waiting.tick(regimen: regimen)
        XCTAssertEqual(waiting.waitingReason, "Waiting for the Mac to be idle.")

        var result = RegimenRun(startedAt: Date())
        result.skippedReason = "No cleaning rules are enabled."
        waiting.finish(result, regimen: regimen)
        XCTAssertNil(waiting.waitingReason, "a finished run is not waiting")
    }

    func testAnIdleRequirementOfZeroNeverWaits() {
        var regimen = makeRegimen(enabled: true)
        regimen.requireIdleMinutes = 0
        XCTAssertNil(CleanRegimenRunner.scheduleBlocker(regimen: regimen, idleSeconds: 0, panelOpen: false))
    }

    func testRequireUserPresentWaitsForTheOpenPanel() {
        var regimen = makeRegimen(enabled: true)
        regimen.requireIdleMinutes = 0
        regimen.requireUserPresent = true

        XCTAssertEqual(
            CleanRegimenRunner.scheduleBlocker(regimen: regimen, idleSeconds: 3600, panelOpen: false),
            "Waiting for the panel to be open."
        )
        XCTAssertNil(CleanRegimenRunner.scheduleBlocker(regimen: regimen, idleSeconds: 3600, panelOpen: true))
    }

    func testRunNowIgnoresTheIdleRequirement() async {
        // "Run Now" is a person asking, so the regimen's conditions gate the
        // schedule and not the button.
        var regimen = makeRegimen(enabled: true)
        regimen.requireIdleMinutes = 30
        let runner = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )
        await runner.runNow(regimen: regimen)?.value
        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
    }

    // MARK: - Lifecycle

    func testStopCanBeCalledFromAnotherThread() {
        // `HogStore.deinit` is not main-actor isolated and still has to stop
        // the runner, so the cancel path has to be callable from any thread.
        let runner = makeRunner()
        runner.start()

        let done = expectation(description: "stop ran off the main thread")
        DispatchQueue.global().async {
            runner.stop()
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testOneHoldersReleaseDoesNotStopTheRunnerForAnother() {
        // The runner is shared, so a store going away must not cancel the
        // schedule another store still depends on.
        let runner = makeRunner()
        runner.acquire()
        runner.acquire()
        XCTAssertTrue(runner.isScheduling)

        runner.release()
        XCTAssertTrue(runner.isScheduling, "one holder is still using it")

        runner.release()
        XCTAssertFalse(runner.isScheduling, "the last holder stops it")
    }

    func testSnapshotRowsCleanInAFinalBatchAfterEveryFileItem() async {
        // Thinning purges the run's own safety snapshot, so snapshot rows
        // must never share or precede a batch that deletes files (Seer
        // finding on PR #375).  An overdue run forces the pressured chunk
        // size, which is what makes the batching observable.
        let now = Date()
        var regimen = makeRegimen(enabled: true, intervalHours: 4, rules: ["app-caches", "snapshots"])
        regimen.requireIdleMinutes = 30
        regimen.pressuredTargetsPerChunk = 2
        regimen.pressuredChunkPauseSeconds = 0
        regimen.chunkPauseSeconds = 0
        regimen.createSnapshotBeforeClean = true
        let defaults = makeDefaults()
        defaults.set(now.addingTimeInterval(-11 * 3600), forKey: "hoghunter.cleaner.regimen.lastRunAt")
        let caches = (1...3).map { i in
            CleanItem(category: .userCaches, title: "Cache\(i)", subtitle: "~/Library/Caches/C\(i)",
                      url: URL(fileURLWithPath: "/tmp/hh-batch-cache-\(i)"), bytes: 1_000, fileCount: 1,
                      lastModified: nil, isSelected: true, detail: nil)
        }
        let snaps = (1...2).map { i in
            CleanItem(category: .apfsSnapshots, title: "Snapshot \(i)", subtitle: "Local snapshot",
                      url: URL(fileURLWithPath: "/"), bytes: 5_000_000_000, fileCount: 1,
                      lastModified: nil, isSelected: false, detail: nil)
        }
        let report = CleanScanReport(
            categories: [
                CleanCategoryReport(category: .userCaches, items: caches, totalBytes: 3_000, selectedBytes: 3_000, itemCount: 3),
                CleanCategoryReport(category: .apfsSnapshots, items: snaps, totalBytes: 10_000_000_000, selectedBytes: 0, itemCount: 2),
            ],
            totalBytes: 10_000_003_000, totalSelectedBytes: 3_000, scannedAt: now, tier: .standard)
        var batches: [[CleanCategory]] = []
        var snapshotFlags: [Bool] = []
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 },
            scanProvider: { _ in report },
            cleanProvider: { items, _, takeSnapshot in
                batches.append(items.map(\.category))
                snapshotFlags.append(takeSnapshot)
                return CleanResult(bytesReclaimed: 1_000, itemsRemoved: items.count, errors: [],
                                   cleanedAt: now, snapshotName: takeSnapshot ? "snap-1" : nil)
            }
        )

        await runner.tick(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.itemsRemoved, 5)
        XCTAssertEqual(batches.count, 3, "two file batches of two and one, then the snapshot batch")
        XCTAssertEqual(batches.last, [.apfsSnapshots, .apfsSnapshots], "snapshot rows clean last, together")
        XCTAssertTrue(batches.dropLast().allSatisfy { !$0.contains(.apfsSnapshots) },
                      "no file batch contains a snapshot row")
        XCTAssertEqual(snapshotFlags, [true, false, false], "one rollback point, taken by the first batch")
    }

    func testTheAppHasOneSharedRunner() {
        // The storage panel and the settings window both need the runner and
        // neither owns it.
        XCTAssertTrue(CleanRegimenRunner.shared === CleanRegimenRunner.shared)
    }

    // MARK: - Ask-first never runs unattended

    func testSchedulableRulesNeverIncludeAskFirst() {
        // `ask-first` is the tier nothing deletes without a human, so a
        // regimen has no business listing it, and a stored regimen naming it
        // loses it at `sanitized()`, which is the migration.
        XCTAssertFalse(CleanRegimen.schedulableRules.contains("ask-first"))
        let regimen = CleanRegimen(enabledRules: ["ask-first", "app-caches"])
        XCTAssertEqual(regimen.sanitized().enabledRules, ["app-caches"])
    }

    func testAskFirstItemsMatchNoSchedulableRule() {
        // Every ask-first category answers to "ask-first" and nothing else,
        // so no schedulable rule set can select one.
        func item(_ category: CleanCategory) -> CleanItem {
            CleanItem(category: category, title: category.rawValue, subtitle: category.rawValue,
                      url: URL(fileURLWithPath: "/tmp/hoghunter-regimen-ask-first"),
                      bytes: 10, fileCount: 1, lastModified: nil, isSelected: true, detail: nil)
        }
        let askFirst = [CleanCategory.orphanedData, .localAIModels, .largeAndOldFiles,
                        .staleBackups, .staleTempRepos].map(item)
        let (pending, reason) = CleanRegimenRunner.pendingItems(
            from: askFirst, rules: Set(CleanRegimen.schedulableRules))
        XCTAssertTrue(pending.isEmpty, "no schedulable rule may select an ask-first item")
        XCTAssertEqual(reason, "Nothing matched the enabled rules.")
    }

    func testARegimenNamingOnlyAskFirstSaysSoAndNeverScans() async {
        // Even handed the unschedulable name directly, the runner sanitizes
        // before it runs: no rules survive, so no scan walks the disk.
        let now = Date()
        let scans = LockedBox(0)
        let cleans = LockedBox(0)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in
                scans.value += 1
                return CleanScanReport(categories: [], totalBytes: 0, totalSelectedBytes: 0, scannedAt: now)
            },
            cleanProvider: { _, _, _ in
                cleans.value += 1
                return CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )
        await runner.runNow(regimen: makeRegimen(enabled: true, intervalHours: 4, rules: ["ask-first"]))?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertEqual(scans.value, 0, "the walk is the expensive part, and there is nothing to find")
        XCTAssertEqual(cleans.value, 0)
    }

    // MARK: - Empty rules never scan

    func testAnEmptyRulesRunNeverScansTheDisk() async {
        // `testARegimenWithNoRulesReclaimsNothingAndSaysSo` pins what the
        // panel says; this pins what the run does not do.  The scan walks the
        // whole disk, so a regimen with no enabled rules must not pay for it.
        let now = Date()
        let scans = LockedBox(0)
        let cleans = LockedBox(0)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            scanProvider: { _ in
                scans.value += 1
                return CleanScanReport(categories: [], totalBytes: 0, totalSelectedBytes: 0, scannedAt: now)
            },
            cleanProvider: { _, _, _ in
                cleans.value += 1
                return CleanResult(bytesReclaimed: 0, itemsRemoved: 0, errors: [], cleanedAt: now)
            }
        )
        await runner.runNow(regimen: makeRegimen(enabled: true, rules: []))?.value

        XCTAssertEqual(runner.lastRun?.skippedReason, "No cleaning rules are enabled.")
        XCTAssertEqual(scans.value, 0)
        XCTAssertEqual(cleans.value, 0)
    }

    // MARK: - Run identity and trigger

    func testManualAndScheduledRunsCarryTheirTrigger() async {
        let manual = makeRunner()
        await manual.runNow(regimen: makeRegimen(enabled: true, rules: []))?.value
        XCTAssertEqual(manual.lastRun?.trigger, .manual)
        XCTAssertNotNil(manual.lastRun?.finishedAt, "finish stamps the run it records")

        let scheduled = makeRunner()
        await scheduled.runNow(regimen: makeRegimen(enabled: true, rules: []), scheduled: true)?.value
        XCTAssertEqual(scheduled.lastRun?.trigger, .scheduled)
        XCTAssertNotEqual(manual.lastRun?.runId, scheduled.lastRun?.runId,
                          "every run carries its own id for the start/finish logs")
    }

    func testAnOverdueOverrideRunCarriesTheOverdueTrigger() async {
        // Same overdue setup as `testAnOverdueRunStartsEvenWhenTheMacIsNeverIdle`:
        // due seven hours ago, the Mac never idle, so the override starts it.
        // With no rules enabled it records its skip without touching a file.
        let key = "hoghunter.cleaner.regimen.lastRunAt"
        let now = Date()
        let defaults = makeDefaults()
        var regimen = makeRegimen(enabled: true, intervalHours: 4)
        regimen.requireIdleMinutes = 30
        defaults.set(now.addingTimeInterval(-11 * 3600), forKey: key)
        let runner = CleanRegimenRunner(
            now: { now },
            defaults: defaults,
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            idleSeconds: { 0 }
        )

        await runner.tick(regimen: regimen)?.value

        XCTAssertEqual(runner.lastRun?.trigger, .overdue)
    }

    // MARK: - Persisted run trail

    func testFinishedRunsPersistNewestFirstAndCapped() {
        let history = makeDefaults()
        let runner = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            historyDefaults: history
        )
        for i in 0..<(CleanRegimenRunner.persistedRunsCap + 2) {
            var run = RegimenRun(startedAt: Date(timeIntervalSince1970: Double(i)))
            run.itemsRemoved = i
            runner.finish(run, regimen: makeRegimen())
        }

        let trail = runner.persistedRecentRuns()
        XCTAssertEqual(trail.count, CleanRegimenRunner.persistedRunsCap)
        XCTAssertEqual(trail.first?.itemsRemoved, CleanRegimenRunner.persistedRunsCap + 1,
                       "newest first, oldest dropped past the cap")

        // A fresh runner over the same suite reads the same trail.
        let other = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            historyDefaults: history
        )
        XCTAssertEqual(other.persistedRecentRuns().count, CleanRegimenRunner.persistedRunsCap)
    }

    func testPersistedRunsDecodeTolerantly() {
        // An old-shape record (before runId/trigger/snapshotName existed)
        // still decodes, an unknown trigger reads as manual, and a record
        // without a start drops itself instead of the whole trail.
        let data = Data("""
        [{"startedAt": 1000, "trigger": "teleport", "itemsRemoved": 3},
         {"nope": true},
         {"startedAt": 2000, "itemsRemoved": 1}]
        """.utf8)
        let runs = CleanRegimenRunner.decodePersistedRuns(data)
        XCTAssertEqual(runs.count, 2)
        XCTAssertEqual(runs[0].trigger, .manual)
        XCTAssertEqual(runs[0].itemsRemoved, 3)
        XCTAssertEqual(runs[1].itemsRemoved, 1)
        XCTAssertEqual(CleanRegimenRunner.decodePersistedRuns(Data("not json".utf8)), [])
    }

    // MARK: - Unattended history record

    func testFinishAppendsAHistoryRecordOnlyWhenItemsWereRemoved() {
        let history = CleanupHistoryStore(inMemory: true)
        let runner = CleanRegimenRunner(
            now: { Date() },
            defaults: makeDefaults(),
            lockProvider: { HousekeeperLock(path: self.lockPath) },
            cleanupHistory: history
        )

        runner.finish(RegimenRun(startedAt: Date()), regimen: makeRegimen())
        XCTAssertTrue(history.allRecords().isEmpty, "a run that removed nothing leaves no row")

        var removed = RegimenRun(startedAt: Date())
        removed.itemsRemoved = 2
        removed.bytesReclaimed = 2_048
        removed.snapshotName = "snap-1"
        runner.finish(removed, regimen: makeRegimen())

        let records = history.allRecords()
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records.first?.source, CleanRegimenRunner.automaticCleanupSource)
        XCTAssertEqual(records.first?.tier, .standard, "a regimen run is always the Standard clean")
        XCTAssertEqual(records.first?.snapshotName, "snap-1")
        XCTAssertEqual(records.first?.itemsRemoved, 2)
        XCTAssertEqual(records.first?.bytesReclaimed, 2_048)
    }
}
