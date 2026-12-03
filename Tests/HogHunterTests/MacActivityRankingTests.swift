import XCTest
@testable import HogHunter

final class MacActivityRankingTests: XCTestCase {
    func testHistoryDirectionReversesTheSameTop25ByCPUOrMemory() {
        let history = HistoryStore(inMemory: true)
        // Disjoint leaders record all 50 processes in one tick.
        let processes = (1...50).map { index in
            process(index, name: "Process \(index)", cpu: Double(index), memory: UInt64(51 - index) * 1_000_000)
        }
        history.record(samples: processes, groupKey: { $0.name }, bundleId: { _ in nil }, coreCount: 8)

        for sort in HogSort.allCases {
            let defaultRows = history.aggregates(lookback: 3600, groupByApp: false, sort: sort)
            XCTAssertEqual(defaultRows.count, 40)
            let descending = history.aggregates(lookback: 3600, groupByApp: false, sort: sort, limit: 25)
            let ascending = history.aggregates(lookback: 3600, groupByApp: false, sort: sort, ascending: true, limit: 25)
            let expectedIndexes = sort == .cpu ? Array((26...50).reversed()) : Array(1...25)
            let expectedKeys = expectedIndexes.map { "\(90_000 + $0)-1" }
            XCTAssertEqual(descending.map(\.key), expectedKeys)
            XCTAssertEqual(ascending.map(\.key), Array(expectedKeys.reversed()))
        }
    }

    func testGroupedHistoryUsesStableMembershipWhenScoresTieAtTheCutoff() {
        let history = HistoryStore(inMemory: true)
        let now = Date()
        let processes = (1...50).map { index in
            process(index, name: "App \(90_000 + index)", cpu: 25, memory: 2_000_000)
        }
        history.record(samples: Array(processes.prefix(25)), groupKey: { $0.name },
                       bundleId: { _ in nil }, coreCount: 8, at: now.addingTimeInterval(-15))
        history.record(samples: Array(processes.suffix(25)), groupKey: { $0.name },
                       bundleId: { _ in nil }, coreCount: 8, at: now)

        let descending = history.aggregates(lookback: 3600, groupByApp: true, sort: .cpu, limit: 25)
        let ascending = history.aggregates(lookback: 3600, groupByApp: true, sort: .cpu, ascending: true, limit: 25)
        XCTAssertEqual(descending.count, 25)
        XCTAssertEqual(ascending.map(\.key), Array(descending.map(\.key).reversed()))
    }

    @MainActor
    func testCurrentTopHogUsesFullSnapshotAcrossGroupingAndActivityChoices() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-activity-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "mac-activity-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HogStore(
            historyURL: directory.appendingPathComponent("history.sqlite"),
            defaults: defaults,
            infisical: IsolatedInfisical.make(),
            cleanupHistory: CleanupHistoryStore(inMemory: true),
            maintain: MaintainStore(supportDirectory: directory, repoRoot: directory, launcher: { _ in true }),
            startImmediately: false
        )
        store.grouping = .processes
        store.sort = .memory
        store.sortAscending = true

        let memoryLeaders = (1...30).map { index in
            process(index, name: "Memory Leader \(index)", cpu: 10, memory: UInt64(index) * 1_000_000)
        }
        let cpuLeaders = [
            process(31, name: "CPU Leader", cpu: 200, memory: 1),
            process(32, name: "Worker App", cpu: 120, memory: 1, path: "/fixture/worker"),
            process(33, name: "Worker App", cpu: 120, memory: 1, path: "/fixture/worker"),
        ]
        var pulse = MachinePulse.empty
        pulse.coreCount = 8
        pulse.sampledAt = Date()
        let snapshot = Snapshot(pulse: pulse, processes: memoryLeaders + cpuLeaders, hasBaseline: true)
        let diskSpace = DiskSpace(freeBytes: 120_000_000_000, totalBytes: 500_000_000_000)

        store.applyLayoutSnapshotForTest(snapshot, cpuHistory: [], diskSpace: diskSpace)
        XCTAssertEqual(store.rows.count, 25)
        XCTAssertFalse(store.rows.contains { $0.name == "CPU Leader" })
        XCTAssertEqual(store.currentTopHog?.name, "CPU Leader")
        XCTAssertEqual(store.currentTopHog?.cpuPercent, 200)

        store.grouping = .apps
        store.sortAscending = false
        store.applyLayoutSnapshotForTest(snapshot, cpuHistory: [], diskSpace: diskSpace)
        XCTAssertEqual(store.rows.count, 25)
        XCTAssertFalse(store.rows.contains { $0.name == "Worker App" })
        XCTAssertEqual(store.currentTopHog?.name, "Worker App")
        XCTAssertEqual(store.currentTopHog?.cpuPercent, 240)

        store.window = .hour
        XCTAssertEqual(store.currentTopHog?.name, "Worker App")
    }

    @MainActor
    func testLiveNearTiesHaveTheSameOrderForEverySamplePermutation() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mac-activity-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let suite = "mac-activity-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = HogStore(
            historyURL: directory.appendingPathComponent("history.sqlite"),
            defaults: defaults,
            infisical: IsolatedInfisical.make(),
            cleanupHistory: CleanupHistoryStore(inMemory: true),
            maintain: MaintainStore(supportDirectory: directory, repoRoot: directory, launcher: { _ in true }),
            startImmediately: false
        )
        let a = process(1, name: "A", cpu: 20.00, memory: 1_000_300, path: "/fixture/a")
        let b = process(2, name: "B", cpu: 20.04, memory: 1_000_200, path: "/fixture/b")
        let c = process(3, name: "C", cpu: 20.08, memory: 1_000_100, path: "/fixture/c")
        var pulse = MachinePulse.empty
        pulse.sampledAt = Date()
        let diskSpace = DiskSpace(freeBytes: 120_000_000_000, totalBytes: 500_000_000_000)

        for grouping: HogGrouping in [.processes, .apps] {
            store.grouping = grouping
            for sort in HogSort.allCases {
                store.sort = sort
                for samples in [[a, b, c], [a, c, b], [b, a, c], [b, c, a], [c, a, b], [c, b, a]] {
                    let snapshot = Snapshot(pulse: pulse, processes: samples, hasBaseline: true)
                    store.applyLayoutSnapshotForTest(snapshot, cpuHistory: [], diskSpace: diskSpace)
                    XCTAssertEqual(store.rows.map(\.name), ["C", "A", "B"])
                }
            }
        }
    }

    private func process(_ index: Int, name: String, cpu: Double, memory: UInt64, path: String = "") -> ProcessSample {
        ProcessSample(
            key: ProcessKey(pid: pid_t(90_000 + index), startTime: 1),
            ppid: 1,
            uid: getuid(),
            name: name,
            path: path,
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
}
