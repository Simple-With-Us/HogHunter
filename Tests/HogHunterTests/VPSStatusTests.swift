import XCTest
@testable import HogHunter

final class VPSStatusTests: XCTestCase {
    private let sampleJSON = """
    {
      "generated_at": "2026-10-18T19:15:03Z",
      "host": "fleet-hetzner-nbg1",
      "devices": {
        "root": {
          "mount": "/",
          "free_bytes": 74097487872,
          "note": "301GB disk: OS, Docker images, all container volumes incl ST DB, dev/agent dirs"
        },
        "tmp": {
          "mount": "/tmp",
          "free_bytes": 16201887744,
          "note": "16GB RAM tmpfs shared by host, builds, docker exec"
        },
        "shm": {
          "mount": "/dev/shm",
          "free_bytes": 16424865792,
          "note": "16GB RAM tmpfs, container shm"
        }
      },
      "app_dbs": {
        "st_app_db": 19904122112,
        "ct_db": 4736902136,
        "um_db": 3457937592
      },
      "cpu": {
        "pct": 24.8,
        "load1": 3.07,
        "cores": 16,
        "source": "proc-stat tick delta 1s"
      },
      "memory": {
        "total_bytes": 32853925888,
        "used_bytes": 9095159808,
        "available_bytes": 23758766080
      },
      "swap": {
        "total_bytes": 18253602816,
        "used_bytes": 9132191744,
        "free_bytes": 9121411072
      },
      "largest_dirs": [
        {"path": "/var/lib/docker", "bytes": 77807898624},
        {"path": "/var/lib/docker/volumes", "bytes": 77448314880},
        {"path": "/data", "bytes": 66587992064},
        {"path": "/data/backups", "bytes": 61563092992}
      ]
    }
    """.data(using: .utf8)!

    func testDecodeSnapshot() throws {
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
        XCTAssertEqual(snapshot.host, "fleet-hetzner-nbg1")
        XCTAssertEqual(snapshot.generatedAt, "2026-10-18T19:15:03Z")
        XCTAssertNotNil(snapshot.generatedAtDate)

        // CPU
        guard let cpu = snapshot.cpu else {
            XCTFail("Missing cpu in snapshot")
            return
        }
        XCTAssertEqual(cpu.pct, 24.8)
        XCTAssertEqual(cpu.load1, 3.07)
        XCTAssertEqual(cpu.cores, 16)
        XCTAssertEqual(cpu.severity, .calm)

        // Memory
        guard let mem = snapshot.memory else {
            XCTFail("Missing memory in snapshot")
            return
        }
        XCTAssertEqual(mem.totalBytes, 32853925888)
        XCTAssertEqual(mem.usedBytes, 9095159808)
        XCTAssertEqual(mem.availableBytes, 23758766080)
        XCTAssertEqual(Int(mem.usedPercentage), 27)
        XCTAssertEqual(mem.severity, .calm)

        // Swap
        guard let swap = snapshot.swap else {
            XCTFail("Missing swap in snapshot")
            return
        }
        XCTAssertEqual(swap.totalBytes, 18253602816)
        XCTAssertEqual(swap.usedBytes, 9132191744)
        XCTAssertEqual(Int(swap.usedPercentage), 50)
        XCTAssertEqual(swap.severity, .elevated)

        // Devices
        let root = snapshot.rootDevice
        XCTAssertNotNil(root)
        XCTAssertEqual(root?.mount, "/")
        XCTAssertEqual(root?.freeBytes, 74097487872)
        XCTAssertEqual(root?.estimatedTotalBytes, 301 * 1024 * 1024 * 1024)
        XCTAssertNotNil(root?.usedFraction)

        let tmp = snapshot.tmpDevice
        XCTAssertNotNil(tmp)
        XCTAssertEqual(tmp?.mount, "/tmp")
        XCTAssertEqual(tmp?.freeBytes, 16201887744)
        XCTAssertEqual(tmp?.estimatedTotalBytes, 16 * 1024 * 1024 * 1024)
        XCTAssertNotNil(tmp?.usedFraction)

        let shm = snapshot.shmDevice
        XCTAssertNotNil(shm)
        XCTAssertEqual(shm?.mount, "/dev/shm")
        XCTAssertEqual(shm?.freeBytes, 16424865792)
        XCTAssertEqual(shm?.estimatedTotalBytes, 16 * 1024 * 1024 * 1024)
        XCTAssertNotNil(shm?.usedFraction)

        // Fleet Extra Device
        let extraSnapJSON = """
        {
          "generated_at": "2026-10-25T12:00:00Z",
          "host": "fleet-hetzner-nbg1",
          "devices": {
            "root": {
              "mount": "/",
              "free_bytes": 50000000000,
              "note": "300GB disk: root"
            },
            "fleet_extra": {
              "mount": "/mnt/fleet-extra",
              "free_bytes": 450000000000,
              "note": "1TB disk: extra volume /mnt/fleet-extra"
            }
          }
        }
        """.data(using: .utf8)!
        let extraSnap = try JSONDecoder().decode(VPSStatusSnapshot.self, from: extraSnapJSON)
        XCTAssertNotNil(extraSnap.fleetExtraDevice)
        XCTAssertEqual(extraSnap.fleetExtraDevice?.mount, "/mnt/fleet-extra")
        XCTAssertEqual(extraSnap.fleetExtraDevice?.estimatedTotalBytes, 1 * 1024 * 1024 * 1024 * 1024)
        XCTAssertNotNil(extraSnap.headline?.extraDiskText)

        // Databases
        XCTAssertEqual(snapshot.appDbs?["st_app_db"], 19904122112)
        XCTAssertEqual(snapshot.appDbs?["ct_db"], 4736902136)
        XCTAssertEqual(snapshot.appDbs?["um_db"], 3457937592)

        // Largest directories
        XCTAssertEqual(snapshot.largestDirs?.count, 4)
        XCTAssertEqual(snapshot.largestDirs?.first?.path, "/var/lib/docker")
        XCTAssertEqual(snapshot.largestDirs?.first?.bytes, 77807898624)
    }

    func testSeverityCalculations() {
        let calmCpu = VPSCPU(pct: 20.0, load1: 1.0, cores: 8)
        XCTAssertEqual(calmCpu.severity, .calm)

        let elevatedCpu = VPSCPU(pct: 65.0, load1: 5.0, cores: 8)
        XCTAssertEqual(elevatedCpu.severity, .elevated)

        let hotCpu = VPSCPU(pct: 92.0, load1: 10.0, cores: 8)
        XCTAssertEqual(hotCpu.severity, .hot)

        let calmMem = VPSMemory(totalBytes: 100, usedBytes: 50, availableBytes: 50)
        XCTAssertEqual(calmMem.severity, .calm)

        let elevatedMem = VPSMemory(totalBytes: 100, usedBytes: 78, availableBytes: 22)
        XCTAssertEqual(elevatedMem.severity, .elevated)

        let hotMem = VPSMemory(totalBytes: 100, usedBytes: 95, availableBytes: 5)
        XCTAssertEqual(hotMem.severity, .hot)

        let calmSwap = VPSSwap(totalBytes: 100, usedBytes: 20, freeBytes: 80)
        XCTAssertEqual(calmSwap.severity, .calm)

        let elevatedSwap = VPSSwap(totalBytes: 100, usedBytes: 55, freeBytes: 45)
        XCTAssertEqual(elevatedSwap.severity, .elevated)

        let hotSwap = VPSSwap(totalBytes: 100, usedBytes: 85, freeBytes: 15)
        XCTAssertEqual(hotSwap.severity, .hot)
    }

    final class Counter: @unchecked Sendable {
        var value = 0
    }

    @MainActor
    func testVPSStatusStoreWithStub() async throws {
        let expected = try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
        let counter = Counter()

        let store = VPSStatusStore(initialHost: "coolify", fetcher: { host in
            counter.value += 1
            if host == "fail.host" {
                throw NSError(domain: "test", code: 42, userInfo: [NSLocalizedDescriptionKey: "Connection refused"])
            }
            return expected
        })

        XCTAssertEqual(store.configuredHost, "coolify")
        XCTAssertNil(store.snapshot)

        store.fetch(force: true)
        // Wait for publication after the background history import finishes.
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.isLoading, "The stub fetch did not finish")

        XCTAssertEqual(counter.value, 1)
        XCTAssertEqual(store.snapshot?.host, "fleet-hetzner-nbg1")
        XCTAssertNil(store.errorMessage)
        XCTAssertNotNil(store.lastFetchDate)

        // Test failure path
        store.setHost("fail.host")
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.isLoading, "The failure fetch did not finish")

        XCTAssertEqual(counter.value, 2)
        XCTAssertNil(store.snapshot)
        XCTAssertEqual(store.errorMessage, "Connection refused")
    }

    private actor SnapshotFixture {
        var reading: VPSStatusSnapshot?

        init(_ reading: VPSStatusSnapshot) { self.reading = reading }

        func set(_ reading: VPSStatusSnapshot?) { self.reading = reading }

        func read() throws -> VPSStatusSnapshot {
            guard let reading else { throw CocoaError(.fileReadUnknown) }
            return reading
        }
    }

    @MainActor
    private func waitForRead(_ store: VPSStatusStore) async throws {
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(store.isLoading)
    }

    @MainActor
    func testCollectorReplayKeepsItsOriginalAgeAndCpuMinute() async throws {
        let oldDate = Date().addingTimeInterval(-1_200)
        let cpu = VPSCPU(pct: 12, load1: 1, cores: 4, source: "snapshot")
        let old = VPSStatusSnapshot(generatedAt: oldDate.ISO8601Format(), host: "fixture", devices: [:], cpu: cpu)
        let live = VPSCPU(pct: 65, load1: 2, cores: 4, source: "live")
        let fixture = SnapshotFixture(old)
        let store = VPSStatusStore(initialHost: "fixture", fetcher: { _ in try await fixture.read() },
                                   liveCpuFetcher: { _ in live })
        defer { store.stopPolling() }

        for _ in 0..<2 {
            store.fetch(force: true)
            try await waitForRead(store)
            XCTAssertTrue(store.isStale)
            XCTAssertNotNil(store.lastFetchDate)
            XCTAssertEqual(store.cpuHistory.buckets.map(\.count), [1])
            XCTAssertEqual(store.cpuHistory.buckets.first?.minute, Int(oldDate.timeIntervalSince1970 / 60))
        }

        store.fetchLiveCpu()
        for _ in 0..<100 where store.liveCpu == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(store.isStale)
        XCTAssertTrue(store.displayCpuWithSource.isLive)
        XCTAssertEqual(store.displayCpu, live)
        XCTAssertEqual(store.cpuHistory.buckets.last?.average, live.pct)

        let fresh = VPSStatusSnapshot(generatedAt: Date().ISO8601Format(), host: "fixture", devices: [:], cpu: cpu)
        await fixture.set(fresh)
        store.fetch(force: true)
        try await waitForRead(store)
        XCTAssertFalse(store.isStale)
        XCTAssertEqual(store.snapshot?.generatedAt, fresh.generatedAt)
    }

    @MainActor
    func testRetryRetainsFailedReadStateUntilSuccess() async throws {
        let fresh = VPSStatusSnapshot(generatedAt: Date().ISO8601Format(), host: "fixture", devices: [:])
        let fixture = SnapshotFixture(fresh)
        let store = VPSStatusStore(initialHost: "fixture", fetcher: { _ in try await fixture.read() })
        defer { store.stopPolling() }
        store.fetch(force: true)
        try await waitForRead(store)
        XCTAssertFalse(store.isStale)

        await fixture.set(nil)
        store.fetch(force: true)
        try await waitForRead(store)
        XCTAssertTrue(store.isStale)

        await fixture.set(fresh)
        store.fetch(force: true)
        XCTAssertTrue(store.isLoading)
        XCTAssertNil(store.errorMessage)
        XCTAssertTrue(store.isStale)
        try await waitForRead(store)
        XCTAssertNil(store.lastReadError)
        XCTAssertFalse(store.isStale)
    }

    @MainActor
    func testStopPollingResetsIsLoading() async throws {
        let store = VPSStatusStore(initialHost: "coolify", fetcher: { _ in
            try await Task.sleep(nanoseconds: 500_000_000)
            throw NSError(domain: "test", code: 1, userInfo: nil)
        })

        store.fetch(force: true)
        XCTAssertTrue(store.isLoading)

        store.stopPolling()
        XCTAssertFalse(store.isLoading)
    }

    /// The store owns its polling: setting a host starts it, clearing the
    /// host stops it, and nothing a view does can leave it stuck.  A view's
    /// lifetime is not a reliable signal (a panel that is hidden without
    /// being torn down never says so), so no view hands out shares.
    @MainActor
    func testTheStoreOwnsItsPolling() {
        let store = VPSStatusStore(initialHost: "", fetcher: { _ in
            throw NSError(domain: "test", code: 1, userInfo: nil)
        })
        XCTAssertFalse(store.isPolling, "no host, no polling")
        store.setHost("coolify")
        XCTAssertTrue(store.isPolling, "a host starts the readings")
        store.setHost("coolify")
        XCTAssertTrue(store.isPolling, "setting the same host again changes nothing")
        store.setHost("")
        XCTAssertFalse(store.isPolling, "clearing the host stops the readings")
    }

    /// The headline is the one-line answer the panel strip and the Maintain
    /// line are built from: the host, then each number with its own severity.
    func testTheHeadlineCarriesEachNumberWithItsOwnSeverity() throws {
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
        let headline = try XCTUnwrap(snapshot.headline)
        XCTAssertEqual(headline.host, "fleet-hetzner-nbg1")
        XCTAssertEqual(headline.cpuText, "25%")
        XCTAssertEqual(headline.cpuSeverity, .calm)
        XCTAssertEqual(headline.memoryText, "28%")
        XCTAssertEqual(headline.memorySeverity, .calm)
        // The root disk: 74 GB (69 GiB) free of an estimated 301 GiB.
        XCTAssertEqual(headline.diskText, "77% used")
        XCTAssertEqual(headline.diskSeverity, .elevated, "three quarters spent is worth a colour")
    }

    /// A snapshot with nothing in it still names its host, and nothing else.
    func testTheHeadlineOfAnEmptySnapshotIsTheHostAlone() throws {
        let json = """
        {"generated_at": "2026-10-18T19:15:03Z", "host": "empty-host", "devices": {}}
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: json)
        let headline = try XCTUnwrap(snapshot.headline)
        XCTAssertEqual(headline.host, "empty-host")
        XCTAssertNil(headline.cpuText)
        XCTAssertNil(headline.memoryText)
        XCTAssertNil(headline.diskText)
    }

    @MainActor
    func testMaintainStoreVPSStoreIntegration() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vps-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let expected = try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
        let configURL = tempDir.appendingPathComponent("config.json")
        try Data("{\"coolify_ssh_host\": \"coolify\"}".utf8).write(to: configURL)

        let maintainStore = MaintainStore(
            supportDirectory: tempDir,
            repoRoot: tempDir,
            launcher: { args in
                if args.count >= 2, args[0] == "--set-coolify-host" {
                    let newHost = args[1]
                    try? Data("{\"coolify_ssh_host\": \"\(newHost)\"}".utf8).write(to: configURL)
                }
                return true
            },
            infisical: nil,
            infisicalStore: nil,
            vpsFetcher: { _ in expected }
        )

        XCTAssertEqual(maintainStore.coolifyHost, "coolify")
        XCTAssertEqual(maintainStore.vpsStore.configuredHost, "coolify")

        maintainStore.setCoolifyHost("coolify-prod")
        for _ in 0..<50 where maintainStore.coolifyHost != "coolify-prod" {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(maintainStore.coolifyHost, "coolify-prod")
        XCTAssertEqual(maintainStore.vpsStore.configuredHost, "coolify-prod")
    }

    /// The live probe's printout becomes a reading with the server watch's
    /// own accounting: busy is every tick but idle, iowait included, over
    /// the one-second window between the two aggregate /proc/stat lines.
    func testParseLiveCpu() {
        let reading = VPSStatusStore.parseLiveCpu("""
            cpu 1000 0 1000 2000 0 0 0 0
            cpu 1050 0 1050 2100 0 0 0 0
            ---
            1.93 0.80 0.40 2/1234 5678
            16
            """)
        XCTAssertEqual(reading?.pct ?? -1, 50, accuracy: 0.001)
        XCTAssertEqual(reading?.load1 ?? -1, 1.93, accuracy: 0.001)
        XCTAssertEqual(reading?.cores, 16)
        XCTAssertEqual(reading?.source, "live proc-stat tick delta 1s")

        // Two hundred ticks of nothing but iowait are a fully busy window:
        // the server watch counts iowait as busy, so the live number must
        // too, or the two CPU numbers on screen would disagree on a host
        // waiting on its disk.
        let ioWait = VPSStatusStore.parseLiveCpu("""
            cpu 1000 0 1000 2000 0 0 0 0
            cpu 1000 0 1000 2000 200 0 0 0
            ---
            0.50 0.40 0.30 1/100 999
            16
            """)
        XCTAssertEqual(ioWait?.pct ?? -1, 100, accuracy: 0.001)
    }

    /// A short, non-numeric or reset window is no reading at all, never a
    /// fictitious zero.
    func testParseLiveCpuRejectsBadWindows() {
        XCTAssertNil(VPSStatusStore.parseLiveCpu(""))
        XCTAssertNil(VPSStatusStore.parseLiveCpu("cpu 1000 0 1000 2000 0 0 0 0"))
        XCTAssertNil(VPSStatusStore.parseLiveCpu("""
            cpu nope nope nope nope
            cpu nope nope nope nope
            ---
            0.5 0.4 0.3 1/1 1
            16
            """))
        // Counters only ever grow; a smaller second read is a reset, not a
        // reading.
        XCTAssertNil(VPSStatusStore.parseLiveCpu("""
            cpu 2000 0 2000 4000 0 0 0 0
            cpu 1000 0 1000 2000 0 0 0 0
            ---
            0.5 0.4 0.3 1/1 1
            16
            """))
        // A truncated printout missing its tail is no reading either: never
        // a zero-core, zero-load host invented from missing lines.
        XCTAssertNil(VPSStatusStore.parseLiveCpu("""
            cpu 1000 0 1000 2000 0 0 0 0
            cpu 1050 0 1050 2100 0 0 0 0
            ---
            """))
    }

    /// A live read publishes the server's CPU between snapshots and feeds
    /// the minute history, so the server's graph fills in like the Mac's.
    @MainActor
    func testLiveCpuProbePublishes() async throws {
        let live = VPSCPU(pct: 42, load1: 1.5, cores: 16, source: "live proc-stat tick delta 1s")
        let store = VPSStatusStore(initialHost: "coolify", fetcher: { _ in
            throw NSError(domain: "test", code: 1, userInfo: nil)
        }, liveCpuFetcher: { _ in live })

        XCTAssertNil(store.liveCpu)
        store.fetchLiveCpu()
        for _ in 0..<100 where store.liveCpu == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.liveCpu, live, "The stub live read did not publish")
        XCTAssertNotNil(store.liveCpuAt)
        XCTAssertFalse(store.isLiveCpuStale)
        XCTAssertEqual(store.displayCpu, live)
        XCTAssertEqual(store.displayCpuWithSource.cpu, live)
        XCTAssertTrue(store.displayCpuWithSource.isLive)
        XCTAssertEqual(store.cpuHistory.bars(at: Date()).compactMap { $0 }.last ?? -1, 42, accuracy: 0.001)
        store.stopPolling()
    }

    /// When the live probe cannot read, the panel falls back to the full
    /// snapshot's CPU: old, but never invented.
    @MainActor
    func testDisplayCpuFallsBackToTheSnapshot() async throws {
        let snapshot = try JSONDecoder().decode(VPSStatusSnapshot.self, from: sampleJSON)
        let store = VPSStatusStore(initialHost: "coolify", fetcher: { _ in
            snapshot
        }, liveCpuFetcher: { _ in
            throw NSError(domain: "test", code: 1, userInfo: nil)
        })

        store.fetch(force: true)
        for _ in 0..<100 where store.isLoading { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.snapshot, "The stub fetch must publish before the fallback can be checked")

        store.fetchLiveCpu()
        // The failing probe publishes nothing; give it the time to fail.
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(store.liveCpu)
        XCTAssertEqual(store.displayCpu, snapshot.cpu)
        XCTAssertEqual(store.displayCpuWithSource.cpu, snapshot.cpu)
        XCTAssertFalse(store.displayCpuWithSource.isLive)
        store.stopPolling()
    }
}
