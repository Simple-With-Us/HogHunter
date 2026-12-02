import XCTest
@testable import HogHunter

/// Server CPU numbers follow the CPU Scale setting, divided by the server's
/// own cores (HH-252).  The collector reports percent of one core, so a
/// workload on a 16-core server read 489%, which alarmed the owner; Per
/// Machine reads it as 30.6%, and the help line always says it in cores.
final class ServerCpuScaleTests: XCTestCase {
    // MARK: - Formatting

    func testPerCoreKeepsTheWholePercentTheServerRowsHaveAlwaysShown() {
        XCTAssertEqual(HogFormat.serverCpu(489, scale: .perCore, cores: 16), "489%")
        XCTAssertEqual(HogFormat.serverCpu(3.4, scale: .perCore, cores: 16), "3%")
        XCTAssertEqual(HogFormat.serverCpuCaption(scale: .perCore, cores: 16), "CPU per core")
        XCTAssertEqual(HogFormat.serverCpuSpoken("489%", scale: .perCore, cores: 16), "489% of one CPU core")
    }

    func testPerMachineDividesByTheServersCoresLikeTheMacRows() {
        XCTAssertEqual(HogFormat.serverCpu(489, scale: .machineShare, cores: 16), "30.6%")
        XCTAssertEqual(HogFormat.serverCpu(1600, scale: .machineShare, cores: 16), "100%")
        XCTAssertEqual(HogFormat.serverCpuCaption(scale: .machineShare, cores: 16), "CPU share of 16 cores")
        XCTAssertEqual(HogFormat.serverCpuSpoken("30.6%", scale: .machineShare, cores: 16), "30.6% of the server’s 16 cores")
    }

    func testUnknownServerCoresStayPerCoreAndNeverBorrowTheMacsCount() {
        for cores in [nil, 0, -4] as [Int?] {
            XCTAssertEqual(HogFormat.serverCpuScale(.machineShare, cores: cores), .perCore)
            XCTAssertEqual(HogFormat.serverCpu(489, scale: .machineShare, cores: cores), "489%")
            XCTAssertEqual(HogFormat.serverCpuCaption(scale: .machineShare, cores: cores), "CPU per core")
            XCTAssertEqual(HogFormat.serverCpuSpoken("489%", scale: .machineShare, cores: cores), "489% of one CPU core")
        }
    }

    func testAMissingOrBrokenReadingKeepsTheDash() {
        for value in [nil, .nan, .infinity, -1] as [Double?] {
            XCTAssertNil(HogFormat.serverCpu(value, scale: .perCore, cores: 16))
            XCTAssertNil(HogFormat.serverCpu(value, scale: .machineShare, cores: 16))
            XCTAssertNil(HogFormat.serverCpuHelp(value, scale: .perCore, cores: 16))
        }
    }

    func testTheHelpLineSaysTheReadingInCoresOnBothScales() {
        XCTAssertEqual(HogFormat.serverCpuHelp(489, scale: .perCore, cores: 16, limitCores: 6),
                       "489% of one core: about 4.9 of 16 cores, capped at 6")
        XCTAssertEqual(HogFormat.serverCpuHelp(489, scale: .machineShare, cores: 16, limitCores: 6),
                       "30.6% of the server: about 4.9 of 16 cores, capped at 6")
        XCTAssertEqual(HogFormat.serverCpuHelp(489, scale: .perCore, cores: 16),
                       "489% of one core: about 4.9 of 16 cores")
        XCTAssertEqual(HogFormat.serverCpuHelp(100, scale: .machineShare, cores: nil, limitCores: 1.5),
                       "100% of one core: about 1 core busy, capped at 1.5")
        XCTAssertEqual(HogFormat.serverCpuHelp(2, scale: .perCore, cores: 16),
                       "2% of one core: under 0.1 of 16 cores")
        XCTAssertEqual(HogFormat.serverCpuHelp(2, scale: .perCore, cores: nil),
                       "2% of one core: under 0.1 cores busy")
        XCTAssertEqual(HogFormat.coreAmount(6), "6")
        XCTAssertEqual(HogFormat.coreAmount(4.89), "4.9")
    }

    // MARK: - Workload cap

    func testTheWorkloadCapDecodesAndAnOlderSnapshotStillDoes() throws {
        let json = """
        {"generated_at":"2026-12-02T07:00:00Z","host":"fixture","devices":{},
         "cpu":{"pct":31,"load1":5,"cores":16},
         "coolify":[
          {"uuid":"capped","name":"Embedder","container":"embedder","type":"application","status":"running",
           "cpu_percent":489,"memory_bytes":100,"cpu_limit_cores":6},
          {"uuid":"older","name":"Worker","container":"worker","type":"application","status":"running",
           "cpu_percent":12,"memory_bytes":100}]}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        let capped = try XCTUnwrap(snapshot.coolify?.first)
        let older = try XCTUnwrap(snapshot.coolify?.last)
        XCTAssertEqual(capped.cpuLimitCores, 6)
        XCTAssertNil(older.cpuLimitCores)
        XCTAssertEqual(try XCTUnwrap(capped.cpuCapFraction), 489.0 / 600.0, accuracy: 0.0001)
        XCTAssertFalse(capped.isAtCpuCap)
        XCTAssertNil(older.cpuCapFraction)
        XCTAssertFalse(older.isAtCpuCap)
    }

    func testAtCapStartsAtNinetyPercentOfTheCap() {
        XCTAssertTrue(workload(cpu: 540, limit: 6).isAtCpuCap)
        XCTAssertTrue(workload(cpu: 600, limit: 6).isAtCpuCap)
        XCTAssertFalse(workload(cpu: 539, limit: 6).isAtCpuCap)
        XCTAssertFalse(workload(cpu: 900, limit: nil).isAtCpuCap)
        XCTAssertFalse(workload(cpu: .nan, limit: 6).isAtCpuCap)
        XCTAssertFalse(workload(cpu: 900, limit: 0).isAtCpuCap)
    }

    // MARK: - Settings copy

    func testThePickerKeepsItsStoredValuesAndNamesNoCoreCount() {
        XCTAssertEqual(CpuScale.perCore.rawValue, "Per Core")
        XCTAssertEqual(CpuScale.machineShare.rawValue, "Share of Machine")
        XCTAssertEqual(CpuScale.perCore.pickerLabel, "Per Core")
        XCTAssertEqual(CpuScale.machineShare.pickerLabel, "Per Machine")
    }

    func testTheExplanationNamesBothMachinesCores() {
        let both = CpuScale.explanation(.machineShare, macCores: 10, serverCores: 16, hasServer: true)
        XCTAssertTrue(both.contains("this Mac: 10 cores, server: 16 cores"))
        XCTAssertFalse(both.contains("  "))
        let perCore = CpuScale.explanation(.perCore, macCores: 10, serverCores: 16, hasServer: true)
        XCTAssertTrue(perCore.contains("this Mac: 10 cores, server: 16 cores"))
        let unknown = CpuScale.explanation(.machineShare, macCores: 10, serverCores: nil, hasServer: true)
        XCTAssertTrue(unknown.contains("this Mac: 10 cores)"))
        XCTAssertTrue(unknown.contains(".\u{00A0} Server rows stay per core"))
        let noServer = CpuScale.explanation(.machineShare, macCores: 10, serverCores: nil, hasServer: false)
        XCTAssertFalse(noServer.contains("Server rows"))
    }

    // MARK: - The phone's server rows

    func testThePhonesServerTextFollowsTheScaleWhileItsSortValueStaysRaw() throws {
        let json = """
        {"generated_at":"2026-12-02T07:00:00Z","host":"fixture","devices":{},
         "cpu":{"pct":31,"load1":5,"cores":16},
         "processes":[{"pid":42,"name":"embedder","start_time":999,"boot_id":"fixture-boot",
          "owner":"root","cpu_percent":489,"memory_bytes":100}],
         "coolify":[{"uuid":"capped","name":"Embedder","container":"embedder","type":"application","status":"running",
          "cpu_percent":489,"memory_bytes":100,"cpu_limit_cores":6}]}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        func build(_ scale: CpuScale) -> CompanionServerStatus {
            CompanionServerStatusBuilder.make(
                configuredHost: "fixture", snapshot: snapshot, error: nil, fetchedAt: nil, cpuHistory: [],
                databaseChange: { _ in nil }, directoryChange: { _ in nil }, cpuScale: scale)
        }
        let perCore = build(.perCore)
        XCTAssertEqual(perCore.processes?.first?.cpuText, "489%")
        XCTAssertEqual(perCore.workloads?.first?.cpuText, "489%")
        let share = build(.machineShare)
        XCTAssertEqual(share.processes?.first?.cpuText, "30.6%")
        XCTAssertEqual(share.workloads?.first?.cpuText, "30.6%")
        XCTAssertEqual(share.processes?.first?.cpuPercent, 489)
    }

    func testTheMemoRebuildsWhenTheScaleChanges() {
        var memo = CompanionServerStatusMemo()
        var builds = 0
        let at = Date()
        func read(_ scale: CpuScale) {
            let key = CompanionServerStatusMemo.Key(host: "h", snapshot: nil, error: nil, fetchedAt: at,
                                                    readingState: .ok, cpuScale: scale)
            _ = memo.status(for: key) {
                builds += 1
                return CompanionServerStatus(state: CompanionServerState.ok.rawValue)
            }
        }
        read(.perCore)
        read(.perCore)
        XCTAssertEqual(builds, 1)
        read(.machineShare)
        XCTAssertEqual(builds, 2)
    }

    private func workload(cpu: Double?, limit: Double?) -> VPSCoolifyResource {
        VPSCoolifyResource(uuid: "u", name: "Worker", container: "worker", type: "application", status: "running",
                           cpuPercent: cpu, memoryBytes: nil, image: nil, startedAt: nil, cpuLimitCores: limit)
    }
}
