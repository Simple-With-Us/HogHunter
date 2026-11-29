import XCTest
@testable import HogHunter

/// HH-239:  a regimen whose scan is partial every time must not re-walk the
/// whole disk every hour forever.  The backoff doubles with each partial run
/// in a row, is capped at the regimen's interval, and a completed run resets it.
@MainActor
final class CleanRegimenPartialBackoffTests: XCTestCase {
    func testBackoffDoublesFromAnHourAndIsCappedAtTheInterval() {
        let hour: TimeInterval = 3600
        XCTAssertEqual(CleanRegimenRunner.partialRetryBackoff, hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 1, intervalHours: 24), hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 2, intervalHours: 24), 2 * hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 3, intervalHours: 24), 4 * hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 5, intervalHours: 24), 16 * hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 6, intervalHours: 24), 24 * hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 400, intervalHours: 24), 24 * hour)
        // A streak of zero (or a corrupt negative count) is treated as the first.
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 0, intervalHours: 24), hour)
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: -3, intervalHours: 24), hour)
        // A regimen set below an hour still waits the base hour.
        XCTAssertEqual(CleanRegimenRunner.partialBackoff(streak: 4, intervalHours: 0.25), hour)
    }

    func testPartialRunsInARowEscalateAndACompletedRunResets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("HHPartialStreak-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let suite = "HHPartialStreak-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let start = Date()
        var current = start
        let item = CleanItem(category: .userCaches, title: "Fixture", subtitle: "Fixture",
            url: root.appendingPathComponent("never-clean"), bytes: 4096, fileCount: 1,
            lastModified: nil, isSelected: true)
        let category = CleanCategoryReport(category: .userCaches, items: [item], totalBytes: 4096,
            selectedBytes: 4096, itemCount: 1)
        let partialReport = CleanScanReport(categories: [category], totalBytes: 4096, totalSelectedBytes: 4096,
            scannedAt: start, isPartial: true, incompleteCategories: [.logsAndDiagnostics])
        let fullReport = CleanScanReport(categories: [category], totalBytes: 4096, totalSelectedBytes: 4096,
            scannedAt: start)
        var usePartial = true
        var plan = CleanRegimen(isEnabled: true, intervalHours: 6, avoidDuringBuilds: false,
            enabledRules: ["app-caches", "logs"])
        plan.createSnapshotBeforeClean = false
        let runner = CleanRegimenRunner(now: { current }, defaults: defaults,
            lockProvider: { HousekeeperLock(path: root.appendingPathComponent("lock")) },
            scanProvider: { _ in usePartial ? partialReport : fullReport },
            exclusionsProvider: { CleanerExclusions() }, cleanProvider: { _, _, _ in
                CleanResult(bytesReclaimed: 4096, itemsRemoved: 1, errors: [], cleanedAt: current)
            })
        let hour: TimeInterval = 3600
        // 1 h, 2 h, 4 h, then the 6 h interval caps it.
        for (streak, wait) in [(1, hour), (2, 2 * hour), (3, 4 * hour), (4, 6 * hour), (5, 6 * hour)] {
            await runner.runNow(regimen: plan)?.value
            XCTAssertEqual(runner.consecutivePartialRuns, streak)
            XCTAssertEqual(runner.partialRetryDate?.timeIntervalSince1970 ?? 0,
                           current.addingTimeInterval(wait).timeIntervalSince1970, accuracy: 1)
            XCTAssertEqual(runner.nextRunDate?.timeIntervalSince1970 ?? 0,
                           current.addingTimeInterval(wait).timeIntervalSince1970, accuracy: 1,
                           "the panel publishes the escalated wait, not the base hour")
            current = current.addingTimeInterval(wait - 60)
            XCTAssertFalse(runner.isDue(regimen: plan, lastRunAt: nil), "still inside the \(streak) backoff")
            current = current.addingTimeInterval(120)
            XCTAssertTrue(runner.isDue(regimen: plan, lastRunAt: nil), "due once the \(streak) backoff passed")
        }
        // A complete scan records the run and resets the streak.
        usePartial = false
        await runner.runNow(regimen: plan)?.value
        XCTAssertEqual(runner.consecutivePartialRuns, 0)
        XCTAssertNil(runner.partialRetryDate)
        XCTAssertEqual(defaults.object(forKey: "hoghunter.cleaner.regimen.lastRunAt") as? Date, current)
        // The next partial run starts again from one hour.
        usePartial = true
        await runner.runNow(regimen: plan)?.value
        XCTAssertEqual(runner.consecutivePartialRuns, 1)
        XCTAssertEqual(runner.partialRetryDate?.timeIntervalSince1970 ?? 0,
                       current.addingTimeInterval(hour).timeIntervalSince1970, accuracy: 1)
    }

    func testAPartialRunRecordedBeforeTheStreakExistedStillWaitsAnHour() throws {
        let suite = "HHPartialLegacy-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let now = Date()
        defaults.set(now.addingTimeInterval(-1800), forKey: "hoghunter.cleaner.regimen.lastPartialRunAt")
        let runner = CleanRegimenRunner(now: { now }, defaults: defaults)
        let plan = CleanRegimen(isEnabled: true, intervalHours: 24, avoidDuringBuilds: false,
            enabledRules: ["app-caches"])
        XCTAssertEqual(runner.consecutivePartialRuns, 0)
        XCTAssertFalse(runner.isDue(regimen: plan, lastRunAt: nil))
        XCTAssertEqual(runner.partialRetryDate?.timeIntervalSince1970 ?? 0,
                       now.addingTimeInterval(1800).timeIntervalSince1970, accuracy: 1)
    }
}
