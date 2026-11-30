import XCTest
@testable import HogHunter

/// Covers the parts of the server snapshot that describe what the server is
/// doing right now: the processes it is running, the Coolify workloads it
/// runs them for, and the tool states with their reasons.
final class VPSActivityTests: XCTestCase {
    private let sampleJSON = """
    {
      "generated_at": "2026-10-26T17:10:37Z",
      "host": "fleet-hetzner-nbg1",
      "devices": {
        "root": {"mount": "/", "free_bytes": 71433809920}
      },
      "cpu": {"pct": 18.3, "load1": 5.25, "cores": 16, "source": "proc-stat tick delta 1s"},
      "memory": {"total_bytes": 32853925888, "used_bytes": 19687982080, "available_bytes": 13165943808},
      "swap": {"total_bytes": 35554012160, "used_bytes": 21024030720, "free_bytes": 14529981440},
      "tool_statuses": [
        {"id": "claude", "name": "Claude Code", "state": "unknown", "count": 0,
         "reason": "runs under an interpreter; not provable from process identity"},
        {"id": "minimax", "name": "MiniMax Code", "state": "running", "count": 1, "reason": "1 process"},
        {"id": "recall", "name": "Fleet Recall", "state": "running", "count": 1, "reason": "1 container"}
      ],
      "processes": [
        {"pid": 1535073, "name": "next-server", "start_time": 197114309, "owner": "root",
         "container": "yagelvqux9e8l1kztif7bf2o", "cpu_percent": 125.39, "memory_bytes": 1186484715},
        {"pid": 4242, "name": "claude", "start_time": 99887766, "owner": "jay",
         "container": null, "cpu_percent": 3.5, "memory_bytes": null}
      ],
      "coolify": [
        {"uuid": "yagelvqux9e8l1kztif7bf2o", "name": "fleet-infra / um-appworker", "container": "yagelvqux9e8l1kztif7bf2o", "type": "application",
         "status": "running", "cpu_percent": 0.72, "memory_bytes": 566860185,
         "image": "yagelvqux9e8l1kztif7bf2o:5cbd", "started_at": "2026-10-26T06:11:38Z"},
        {"uuid": "qdrant-ookh0qmlgrbxlwbbe6lolx6g", "name": "trading-analytics-fleet / qdrant-st", "container": "qdrant-ookh0qmlgrbxlwbbe6lolx6g",
         "type": "service", "status": "unhealthy", "cpu_percent": 158.34, "memory_bytes": 3826815860,
         "image": "qdrant/qdrant:v1.19.0", "started_at": "2026-10-03T00:00:00Z"}
      ]
    }
    """.data(using: .utf8)!

    private func decode() throws -> VPSStatusSnapshot {
        try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
    }

    func testProcessListDecodesWithIdentityAndOwners() throws {
        let snapshot = try decode()
        let processes = try XCTUnwrap(snapshot.processes)
        XCTAssertEqual(processes.count, 2)

        let server = processes[0]
        XCTAssertEqual(server.pid, 1535073)
        XCTAssertEqual(server.name, "next-server")
        XCTAssertEqual(server.startTime, 197114309)
        XCTAssertEqual(server.owner, "root")
        XCTAssertEqual(server.container, "yagelvqux9e8l1kztif7bf2o")
        XCTAssertEqual(server.cpuPercent, 125.39)
        XCTAssertEqual(server.memoryBytes, 1186484715)
        // A workload the process belongs to is the group the owner thinks in.
        XCTAssertEqual(server.group, "yagelvqux9e8l1kztif7bf2o")

        let seat = processes[1]
        XCTAssertNil(seat.container)
        XCTAssertEqual(seat.group, "jay")
        XCTAssertNil(seat.memoryBytes)
    }

    func testCoolifyResourcesDecodeWithTheirHealth() throws {
        let snapshot = try decode()
        let workloads = try XCTUnwrap(snapshot.coolify)
        XCTAssertEqual(workloads.count, 2)

        let healthy = workloads[0]
        XCTAssertEqual(healthy.name, "fleet-infra / um-appworker")
        XCTAssertEqual(healthy.type, "application")
        XCTAssertTrue(healthy.isHealthy)
        XCTAssertEqual(healthy.cpuPercent, 0.72)
        XCTAssertEqual(healthy.memoryBytes, 566860185)

        let unhealthy = workloads[1]
        XCTAssertEqual(unhealthy.type, "service")
        XCTAssertFalse(unhealthy.isHealthy)
    }

    func testToolStatesCarryTheirReason() throws {
        let snapshot = try decode()
        let tools = try XCTUnwrap(snapshot.toolStatuses)
        XCTAssertEqual(tools.count, 3)

        let unknown = tools[0]
        XCTAssertEqual(unknown.state, .unknown)
        // An unknown state without a reason is a dot nobody can act on.
        XCTAssertEqual(unknown.reason, "runs under an interpreter; not provable from process identity")

        XCTAssertEqual(tools[1].state, .running)
        XCTAssertEqual(tools[1].count, 1)
        XCTAssertEqual(tools[2].reason, "1 container")
    }

    func testOptionalSwapPressureAndControlIdentityDecode() throws {
        let json = """
        {"generated_at":"2026-11-03T15:00:00Z","host":"fixture","devices":{},
         "memory_pressure":{"sampled_at":"2026-11-03T15:00:00Z","duration_seconds":1,
          "swap_in_bytes_per_second":4096,"swap_out_bytes_per_second":8192,
          "memory_some_avg10":12.5,"memory_full_avg10":3.25},
         "processes":[{"pid":42,"name":"worker","start_time":999,"boot_id":"fixture-boot",
          "owner":"root","cpu_percent":3,"memory_bytes":100,"swap_bytes":200,"nice":19,
          "allowed_actions":["quit","tame","sample"]}],
         "coolify":[{"uuid":"fixture","name":"Worker","container":"worker","type":"application","status":"running",
          "container_id":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
          "started_at":"2026-11-03T00:00:00Z","allowed_actions":["stop","restart"]}]}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        let process = try XCTUnwrap(snapshot.processes?.first)
        XCTAssertEqual(process.swapBytes, 200)
        XCTAssertEqual(process.id, "fixture-boot:42:999")
        XCTAssertTrue(process.isTamed)
        XCTAssertTrue(process.can(action: "sample"))
        XCTAssertFalse(process.can(action: "force-quit"))
        XCTAssertTrue(snapshot.coolify?.first?.can(action: "restart") == true)
        let pressure = try XCTUnwrap(snapshot.memoryPressure)
        XCTAssertEqual(pressure.swapOutBytesPerSecond, 8192)
        XCTAssertEqual(pressure.memoryFullAvg10, 3.25)
        let sourceDate = try XCTUnwrap(pressure.sampledAtDate)
        XCTAssertTrue(pressure.isFresh(relativeTo: sourceDate.addingTimeInterval(30)))
        XCTAssertFalse(pressure.isFresh(relativeTo: sourceDate.addingTimeInterval(1800)))
    }

    func testASnapshotWithoutTheNewSectionsStillDecodes() throws {
        /// An older server snapshot carries none of the new readings, and the
        /// app must keep working against it.
        let oldJSON = """
        {"generated_at": "2026-10-18T19:15:03Z", "host": "fleet-hetzner-nbg1", "devices": {}}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: oldJSON)
        XCTAssertNil(snapshot.processes)
        XCTAssertNil(snapshot.coolify)
        XCTAssertNil(snapshot.toolStatuses)
        XCTAssertNil(snapshot.memoryPressure)
        XCTAssertNil(snapshot.storageDiagnostics)
    }

    func testContainerStorageDiagnosticsDecodeWithoutAddingOverlappingCategories() throws {
        let json = """
        {"generated_at":"2026-11-03T15:00:00Z","host":"fixture","devices":{},
         "storage_diagnostics":{"sampled_at":"2026-11-03T15:00:00Z","duration_seconds":7,"status":"complete",
          "daemon":{"status":"complete","uses_containerd":true},
          "categories":{"status":"complete","items":[
           {"id":"images","total_count":23,"active_count":16,"size_bytes":36820000000,"engine_reclaimable_bytes":17870000000},
           {"id":"build_cache","total_count":62,"active_count":5,"size_bytes":21400000000,"engine_reclaimable_bytes":9779000000}]},
          "blobs":{"status":"complete","allocated_bytes":9338941440,"baseline_status":"complete","change_bytes":-4096}}}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        let storage = try XCTUnwrap(snapshot.storageDiagnostics)
        XCTAssertTrue(storage.daemon.usesContainerd == true)
        XCTAssertEqual(storage.categories.items.map(\.sizeBytes), [36_820_000_000, 21_400_000_000])
        XCTAssertEqual(storage.blobs.changeBytes, -4096)
        let source = ISO8601DateFormatter().date(from: "2026-11-03T15:00:00Z")!
        XCTAssertTrue(storage.isFresh(relativeTo: source.addingTimeInterval(30)))
        XCTAssertFalse(storage.isFresh(relativeTo: source.addingTimeInterval(1800)))
    }

    func testUnavailableContainerStorageKeepsMissingMeasurementsUnavailable() throws {
        let json = """
        {"generated_at":"2026-11-03T15:00:00Z","host":"fixture","devices":{},
         "storage_diagnostics":{"sampled_at":"2026-11-03T15:00:00Z","duration_seconds":10,"status":"unavailable",
          "daemon":{"status":"unavailable"},"categories":{"status":"unavailable","items":[]},
          "blobs":{"status":"unavailable","baseline_status":"unavailable"}}}
        """.data(using: .utf8)!
        let storage = try XCTUnwrap(JSONDecoder().decode(VPSStatusSnapshot.self, from: json).storageDiagnostics)
        XCTAssertEqual(storage.status, "unavailable")
        XCTAssertTrue(storage.categories.items.isEmpty)
        XCTAssertNil(storage.blobs.allocatedBytes)
        XCTAssertNil(storage.blobs.changeBytes)
    }

    func testCPURanksRawReadingsAndKeepsTiesStableAcrossSnapshots() {
        let high = process(pid: 1, cpu: 20.4, memory: 100)
        let lower = process(pid: 2, cpu: 20.1, memory: 90)
        let tie = process(pid: 3, cpu: 20.1, memory: 110)
        let unknown = process(pid: 4, cpu: .nan, memory: nil)

        let result = ServerProcessRank.cpu.sorted([tie, lower, unknown, high])
        XCTAssertEqual(result.map(\.pid), [1, 2, 3, 4])
        XCTAssertEqual(ServerProcessRank.cpu.sorted([unknown, lower, high, tie]).map(\.id), result.map(\.id))
    }

    func testMemoryRanksRawBytesAheadOfZeroAndMissingReadings() {
        let missing = process(pid: 1, cpu: 100, memory: nil)
        let zero = process(pid: 2, cpu: 10, memory: 0)
        let lower = process(pid: 3, cpu: 5, memory: 1_070_000_000)
        let high = process(pid: 4, cpu: 0, memory: 1_070_000_001)

        let result = ServerProcessRank.memory.sorted([missing, lower, high, zero])
        XCTAssertEqual(result.map(\.pid), [4, 3, 2, 1])
    }

    private func process(pid: Int, cpu: Double, memory: Int64?) -> VPSProcess {
        VPSProcess(pid: pid, name: "fixture", startTime: 1, owner: nil, container: nil,
                   cpuPercent: cpu, memoryBytes: memory, bootID: "fixture-boot")
    }
}
