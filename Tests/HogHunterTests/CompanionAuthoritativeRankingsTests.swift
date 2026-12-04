import XCTest
@testable import HogHunter

/// HH-255: the phone ranks authoritative CPU and Memory shortlists from the
/// same sample, window and grouping as the Mac's active rows.  The active
/// rows keep the Mac's own sort (an older phone reads only those), while a
/// current phone picks the shortlist for the metric it is ranking by, so a
/// true leader in the other metric is present even when it never made the
/// Mac's displayed top 25.
final class CompanionAuthoritativeRankingsTests: XCTestCase {
    private func hogRow(_ id: String, _ name: String, cpu: Double, memory: UInt64,
                        pid: pid_t? = nil, canQuit: Bool = true) -> HogRow {
        HogRow(
            id: id,
            keys: pid.map { [ProcessKey(pid: $0, startTime: 7)] } ?? [],
            name: name, detail: "", cpuPercent: cpu, memoryBytes: memory,
            peakMemoryBytes: nil, presence: nil, icon: nil, path: nil,
            isApp: false, isGroup: false, canQuit: canQuit,
            quitBlockReason: canQuit ? nil : "protected"
        )
    }

    private func snapshot(rows: [HogRow], cpuRows: [HogRow]? = nil, memoryRows: [HogRow]? = nil) -> CompanionSnapshot {
        CompanionSnapshotBuilder.make(
            hostName: "Test Mac", sampledAt: Date(), hasBaseline: true,
            window: .now, grouping: .processes, scale: .perCore, pulse: MachinePulse.empty,
            rows: rows, cpuRows: cpuRows, memoryRows: memoryRows
        )
    }

    /// The CPU leader and the Memory leader are different rows, and the
    /// Mac's active (CPU) rows omit the Memory leader entirely.  Ranking by
    /// Memory on the phone must still surface it, and ranking by CPU must
    /// keep the CPU leader first.
    func testDisjointLeadersRankFromTheirOwnShortlists() {
        let cpuLeader = hogRow("p-1-7", "CPU Leader", cpu: 90, memory: 10, pid: 1)
        let memoryLeader = hogRow("p-2-7", "Memory Leader", cpu: 1, memory: 9_000, pid: 2)
        let snap = snapshot(rows: [cpuLeader], cpuRows: [cpuLeader], memoryRows: [memoryLeader, cpuLeader])

        XCTAssertEqual(snap.rows.map(\.id), ["p-1-7"], "the active rows are preserved for older clients")
        XCTAssertEqual(snap.macActivityRows(memoryFirst: false).first?.id, "p-1-7")
        XCTAssertEqual(snap.macActivityRows(memoryFirst: true).first?.id, "p-2-7")
        XCTAssertEqual(snap.advertisedRows.map(\.id), ["p-1-7", "p-2-7"])
    }

    /// Both directions: a Memory-sorted Mac's active rows omit the CPU
    /// leader, and the phone's CPU ranking comes from the CPU shortlist.
    func testCPULeaderAbsentFromMemorySortedActiveRows() {
        let cpuLeader = hogRow("p-1-7", "CPU Leader", cpu: 90, memory: 10, pid: 1)
        let memoryLeader = hogRow("p-2-7", "Memory Leader", cpu: 1, memory: 9_000, pid: 2)
        let snap = snapshot(rows: [memoryLeader], cpuRows: [cpuLeader, memoryLeader], memoryRows: [memoryLeader])

        XCTAssertEqual(snap.macActivityRows(memoryFirst: false).first?.id, "p-1-7")
        XCTAssertEqual(snap.macActivityRows(memoryFirst: true).first?.id, "p-2-7")
    }

    /// An older Mac sends no shortlists: the fields decode as nil and the
    /// phone ranks the active rows exactly as before.
    func testOlderMacWithoutShortlistsFallsBackToActiveRows() throws {
        let active = hogRow("p-1-7", "Only Row", cpu: 5, memory: 50, pid: 1)
        let snap = snapshot(rows: [active])
        XCTAssertNil(snap.cpuRows)
        XCTAssertNil(snap.memoryRows)

        let decoded = try CompanionJSON.decode(CompanionJSON.encode(snap))
        XCTAssertNil(decoded.cpuRows)
        XCTAssertNil(decoded.memoryRows)
        XCTAssertEqual(decoded.macActivityRows(memoryFirst: false).map(\.id), ["p-1-7"])
        XCTAssertEqual(decoded.macActivityRows(memoryFirst: true).map(\.id), ["p-1-7"])
    }

    /// An empty shortlist is no shortlist: when a history aggregate on
    /// the Mac returns nothing while the active rows exist, the phone
    /// ranks the active rows instead of rendering an empty dashboard.
    func testEmptyShortlistsFallBackToActiveRows() {
        let active = hogRow("p-1-7", "Only Row", cpu: 5, memory: 50, pid: 1)
        let snap = snapshot(rows: [active], cpuRows: [], memoryRows: [])

        XCTAssertEqual(snap.macActivityRows(memoryFirst: false).map(\.id), ["p-1-7"])
        XCTAssertEqual(snap.macActivityRows(memoryFirst: true).map(\.id), ["p-1-7"])
        XCTAssertEqual(snap.shortlistRows(memoryFirst: false).map(\.id), ["p-1-7"])
        XCTAssertEqual(snap.shortlistRows(memoryFirst: true).map(\.id), ["p-1-7"])
    }

    /// Tied server rows pick the same winner on the phone and the Mac:
    /// the shortlists break ties by `id`, matching
    /// `ServerProcessRank.sorted`, even where id order and pid order
    /// disagree ("...:1000:..." sorts before "...:999:...").
    func testServerShortlistTiesBreakByIDLikeTheMacRanking() {
        let tied = [serverProcess(999, cpu: 0, memory: 100), serverProcess(1000, cpu: 0, memory: 100)]

        XCTAssertEqual(CompanionServerStatusBuilder.cpuShortlist(tied).map(\.pid), [1000, 999])
        XCTAssertEqual(CompanionServerStatusBuilder.memoryShortlist(tied).map(\.pid), [1000, 999])
    }

    /// The shortlists round-trip through the wire codec unchanged.
    func testShortlistsRoundTrip() throws {
        let cpuLeader = hogRow("p-1-7", "CPU Leader", cpu: 90, memory: 10, pid: 1)
        let memoryLeader = hogRow("p-2-7", "Memory Leader", cpu: 1, memory: 9_000, pid: 2)
        let snap = snapshot(rows: [cpuLeader], cpuRows: [cpuLeader], memoryRows: [memoryLeader])
        let decoded = try CompanionJSON.decode(CompanionJSON.encode(snap))
        XCTAssertEqual(decoded.cpuRows?.map(\.id), ["p-1-7"])
        XCTAssertEqual(decoded.memoryRows?.map(\.id), ["p-2-7"])
        XCTAssertEqual(decoded.memoryRows?.first?.canQuit, true)
    }

    /// History rows carry no process keys, so a shortlist built from them
    /// stays read-only: the target index holds nothing for them, while a
    /// live row that appears only on a shortlist resolves by its row id.
    func testHistoryShortlistRowsStayReadOnlyAndLiveShortlistRowsResolve() {
        let history = hogRow("h-history", "History Row", cpu: 80, memory: 8_000, canQuit: false)
        let liveOnly = hogRow("p-2-7", "Memory Leader", cpu: 1, memory: 9_000, pid: 2)
        let targets = CompanionTargets.index([history, liveOnly])

        XCTAssertNil(targets["h-history"])
        XCTAssertNil(CompanionTargets.resolve(CompanionProcessRequest(rowId: "h-history", pid: nil), in: targets))
        let resolved = CompanionTargets.resolve(CompanionProcessRequest(rowId: "p-2-7", pid: nil), in: targets)
        XCTAssertEqual(resolved?.members, [ProcessKey(pid: 2, startTime: 7)])
        XCTAssertNil(CompanionTargets.resolve(CompanionProcessRequest(rowId: "p-999-7", pid: nil), in: targets),
                     "a row the Mac never advertised does not resolve")
    }

    // MARK: - Server shortlists

    private func serverProcess(_ pid: Int, cpu: Double, memory: Int64?) -> VPSProcess {
        VPSProcess(pid: pid, name: "p\(pid)", startTime: 5, owner: nil, container: nil,
                   cpuPercent: cpu, memoryBytes: memory, bootID: "b", allowedActions: ["quit"])
    }

    /// The collector's sample holds more rows than the phone's block used to
    /// carry, and its Memory leader sits beyond the old first-12 slice.  The
    /// block's CPU list is the CPU shortlist, its Memory list holds the
    /// Memory leader, and the phone's per-ranking sample picks the right one.
    func testServerShortlistsComeFromTheFullSampledSample() {
        var sampled = (0..<20).map { serverProcess(100 + $0, cpu: Double(20 - $0), memory: 100) }
        sampled.append(serverProcess(999, cpu: 0, memory: 9_000_000))
        let status = CompanionServerStatusBuilder.make(
            configuredHost: "h",
            snapshot: VPSStatusSnapshot(generatedAt: CompanionServerStatusTests_iso(Date()), host: "h", devices: [:], processes: sampled),
            error: nil, fetchedAt: nil, cpuHistory: [],
            databaseChange: { _ in nil }, directoryChange: { _ in nil }
        )

        XCTAssertEqual(status.processCount, 21)
        XCTAssertEqual(status.processes?.count, CompanionServerStatusBuilder.processLimit)
        XCTAssertEqual(status.processes?.first?.name, "p100", "the CPU shortlist leads with the CPU leader")
        XCTAssertFalse(status.processes?.contains(where: { $0.name == "p999" }) ?? true,
                       "the Memory leader is outside the CPU shortlist")
        XCTAssertEqual(status.memoryProcesses?.first?.name, "p999", "and leads the Memory shortlist")
        XCTAssertEqual(status.processes(for: .memory)?.first?.name, "p999")
        XCTAssertEqual(status.processes(for: .cpu)?.first?.name, "p100")

        let advertised = CompanionServerStatusBuilder.advertisedProcesses(sampled)
        XCTAssertTrue(advertised.contains(where: { $0.pid == 999 }), "actions resolve against the advertised union")
        XCTAssertFalse(advertised.contains(where: { $0.pid == 119 }), "a row on neither shortlist is not advertised")
    }

    /// An older Mac's server block has no Memory shortlist: the phone ranks
    /// the one list it was sent for both choices.
    func testOlderMacServerBlockFallsBackToTheOneList() throws {
        var status = CompanionServerStatus(state: "ok")
        let row = CompanionServerProcess(id: "0123456789abcdef", name: "only", cpuPercent: 3, memoryBytes: 30)
        status.processes = [row]
        XCTAssertNil(status.memoryProcesses)
        XCTAssertEqual(status.processes(for: .memory), [row])
        XCTAssertEqual(status.processes(for: .cpu), [row])

        var snap = CompanionTestSnapshots.plain()
        snap.server = status
        let decoded = try CompanionJSON.decode(CompanionJSON.encode(snap))
        XCTAssertNil(decoded.server?.memoryProcesses)
        XCTAssertEqual(decoded.server?.processes(for: .memory), [row])
    }
}

/// The server status tests' ISO stamp, reused so this file needs no second
/// formatter.
private func CompanionServerStatusTests_iso(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.string(from: date)
}
