import XCTest
@testable import HogHunter

/// The fixture's project.  Synthetic, like every value in this file.
private let seedProject = "00000000-1111-2222-3333-444444444444"

/// A fake Infisical whose writes become visible to the next fetch, and which
/// can hold one chosen key's write until the test releases it.  The held write
/// lands when it is released, the way a slow request would.  It answers as a
/// scoped service token that reads and writes `/` in `prod`, the only kind of
/// connection the owner allows for a new configuration.  Synthetic values
/// only; no URLSession and no Keychain.
@MainActor
private final class SeedClient: InfisicalServing {
    var secrets: [String: String] = [:]
    var written: [(key: String, value: String)] = []
    var failFetch = false
    var holdKey: String?
    var gate: SeedGate<Void>?
    /// The next write of this key, other than a held one, fails once.
    var failKey: String?

    func login(clientId: String, clientSecret: String) async throws -> String {
        XCTFail("A service-token connection never logs in")
        throw InfisicalError.invalidScope
    }

    func tokenMetadata(token: String) async throws -> InfisicalTokenMetadata {
        InfisicalTokenMetadata(projectId: seedProject, scopes: [.init(environment: "prod", secretPath: "/")],
                               permissions: ["read", "write"])
    }

    func fetchSecrets(accessToken: String, environment: String, projectId: String) async throws -> [String: String] {
        if failFetch { throw InfisicalError.httpStatus(500, "") }
        return secrets
    }

    func upsertSecret(accessToken: String, environment: String, key: String, value: String, projectId: String) async throws {
        if key == holdKey, let gate {
            holdKey = nil
            try await gate.wait()
        } else if key == failKey {
            failKey = nil
            throw InfisicalError.httpStatus(500, "")
        }
        written.append((key, value))
        secrets[key] = value
    }
}

/// The same gate as `InfisicalProjectSelectionTests.ProjectGate`.
@MainActor
private final class SeedGate<Value> {
    let entered: XCTestExpectation
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ entered: XCTestExpectation) { self.entered = entered }

    func wait() async throws -> Value {
        try await withCheckedThrowingContinuation {
            continuation = $0
            entered.fulfill()
        }
    }

    func finish(_ result: Result<Value, Error>) {
        continuation?.resume(with: result)
        continuation = nil
    }
}

/// HH-271:  Push seeds what Infisical is missing, overwrites only the three
/// settings a Settings window edit cannot write through, and holds no copy of
/// a setting that has its own writer.
@MainActor
final class InfisicalSeedTests: XCTestCase {
    private struct Fixture {
        let client: SeedClient
        let infisical: InfisicalSettings
        let cache: InfisicalStore
        let maintain: MaintainStore
        let directory: URL
        let launches: CompanionLocked<[[String]]>
    }

    private let retention = InfisicalKey.maintainJanitorRetireMinDays

    /// The six steps Push hands to `setStepEnabled`:  the catalog steps with a
    /// key in `InfisicalKey.allNonSecret`.
    private let ownedSteps: Set<String> = [
        "shutdown_simulators", "xcode_derived_data", "cleanmymac_cli",
        "coolify_remote", "janitor_worktree_retire", "janitor_cache_reclaim",
    ]

    /// - Parameter refreshed:  false leaves the cache unfetched, as at launch
    ///   before the first refresh lands.
    private func makeFixture(secrets: [String: String], jsonRetireDays: Int? = nil, refreshed: Bool = true) async throws -> Fixture {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter-seed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        if let jsonRetireDays {
            let data = try JSONSerialization.data(withJSONObject: ["lanes": ["retire_min_days": jsonRetireDays]])
            try data.write(to: directory.appendingPathComponent("config.json"))
        }

        let client = SeedClient()
        client.secrets = secrets
        let cache = InfisicalStore()
        let infisical = InfisicalSettings(
            client: client,
            store: cache,
            credentialProvider: {
                InfisicalCredential(
                    clientId: "", clientSecret: "", projectId: seedProject, mode: .serviceTokens, secretPath: "/",
                    serviceTokens: [InfisicalServiceToken(projectId: seedProject, secretPath: "/",
                                                          token: "synthetic-seed-token", reads: true, writes: true)]
                )
            }
        )
        if refreshed {
            await infisical.refresh()
            XCTAssertTrue(infisical.isConfigured)
            XCTAssertNotNil(infisical.lastRefresh)
        }

        let launches = CompanionLocked<[[String]]>([])
        let maintain = MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { arguments in
                launches.withLock { $0.append(arguments) }
                return true
            },
            infisical: infisical,
            infisicalStore: cache
        )
        return Fixture(client: client, infisical: infisical, cache: cache, maintain: maintain, directory: directory, launches: launches)
    }

    /// A store on the fixture's Infisical and MaintainStore.  Without
    /// `maintain:`, HogStore would build one on `InfisicalSettings.shared`.
    private func makeStore(_ f: Fixture) throws -> (store: HogStore, defaults: UserDefaults) {
        let suite = "hoghunter.tests.seed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = HogStore(historyURL: isolatedHistoryURL(), defaults: defaults, infisical: f.infisical, maintain: f.maintain, startImmediately: false)
        return (store, defaults)
    }

    private func push(_ f: Fixture, currentValues: [String: String] = [:], localFallbacks: [String: String] = [:]) async throws -> InfisicalSeed.Result {
        try await InfisicalSeed.push(
            infisical: f.infisical,
            currentValues: currentValues,
            owners: f.maintain.infisicalSeedOwners(),
            localFallbacks: { localFallbacks },
            expectedGeneration: f.infisical.connectionGeneration
        )
    }

    private func written(_ f: Fixture, _ key: String) -> [String] {
        f.client.written.filter { $0.key == key }.map { $0.value }
    }

    private func configRetireDays(_ f: Fixture) throws -> Int? {
        let data = try Data(contentsOf: f.directory.appendingPathComponent("config.json"))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["lanes"] as? [String: Any])?["retire_min_days"] as? Int
    }

    /// Past the retention save's 300 ms debounce and its write.
    private func waitForRetentionSave(_ f: Fixture) async throws {
        for _ in 0..<300 where !f.maintain.worktreeRetireDaysPersisted {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(f.maintain.worktreeRetireDaysPersisted)
    }

    /// Waits until the saves Push handed over have reached the launcher:  one
    /// `--set-step` per handed-off step and one `--set-coolify-host`.  Their
    /// tails can still run afterwards, but they hold `[weak self]`, so once the
    /// test's store is gone they do nothing.
    private func waitForHandedOffSaves(_ f: Fixture, steps: Int, hosts: Int = 1) async throws {
        func counts() -> (steps: Int, hosts: Int) {
            let all = f.launches.value
            return (all.filter { $0.first == "--set-step" }.count, all.filter { $0.first == "--set-coolify-host" }.count)
        }
        for _ in 0..<300 where counts().steps < steps || counts().hosts < hosts {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(counts().steps, steps)
        XCTAssertEqual(counts().hosts, hosts)
    }

    /// Jet's case on PR 452.  Infisical lacks the retention and this Mac holds
    /// 7.  Push is parked on another key when a Maintenance save of 5 lands.
    /// Push must not then write the 7 it could have read at the start, and
    /// after a refresh Infisical, the store and the scheduler's `config.json`
    /// all say 5.
    func testAMaintenanceSaveWhilePushIsParkedIsNotOverwritten() async throws {
        let f = try await makeFixture(secrets: [:], jsonRetireDays: 7)
        XCTAssertEqual(f.maintain.worktreeRetireMinDays, 7)
        let store = try makeStore(f).store

        // A key Infisical lacks, with no writer in the app, that Push reaches
        // after its read and before the retention.
        let parked = InfisicalKey.reclaimCriticalFreeGb
        let parkedIndex = try XCTUnwrap(InfisicalKey.allNonSecret.firstIndex(of: parked))
        let retentionIndex = try XCTUnwrap(InfisicalKey.allNonSecret.firstIndex(of: retention))
        XCTAssertLessThan(parkedIndex, retentionIndex)
        let gate = SeedGate<Void>(expectation(description: "Push parked on \(parked)"))
        f.client.holdKey = parked
        f.client.gate = gate

        let pushing = Task { try await store.pushToInfisical(expectedGeneration: f.infisical.connectionGeneration, regimen: { CleanRegimen() }) }
        await fulfillment(of: [gate.entered], timeout: 5)

        f.maintain.worktreeRetireMinDays = 5
        f.maintain.saveWorktreeRetireMinDays()
        try await waitForRetentionSave(f)
        XCTAssertEqual(f.client.secrets[retention], "5")

        gate.finish(.success(()))
        _ = try await pushing.value
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)
        await f.infisical.refresh()

        // A captured value would write ["5", "7"]; a copy of the cache taken at
        // the read would hand the retention off again and write ["5", "5"].
        XCTAssertEqual(written(f, retention), ["5"])
        XCTAssertEqual(f.cache.string(for: retention), "5")
        XCTAssertEqual(f.maintain.worktreeRetireMinDays, 5)
        XCTAssertEqual(try configRetireDays(f), 5)
    }

    /// The owner's values stay:  a reclaim threshold set in the dashboard, a
    /// step turned on, a step turned off, and the retention.  Before HH-271
    /// Push sent the shipped default for the first three and wrote this Mac's
    /// retention back over the one Infisical held.
    func testPushLeavesEverySettingInfisicalHoldsAlone() async throws {
        let held = [
            InfisicalKey.reclaimCriticalFreeGb: "30",
            InfisicalKey.maintainStepCoolifyRemote: "true",
            InfisicalKey.maintainStepXcodeDerivedData: "false",
            retention: "9",
        ]
        let f = try await makeFixture(secrets: held)

        let result = try await push(f)
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count - 2)

        for (key, value) in held {
            XCTAssertEqual(f.client.secrets[key], value, key)
        }
        XCTAssertFalse(f.client.written.contains { held[$0.key] != nil })
        XCTAssertEqual(result.leftAlone, held.count)
        XCTAssertEqual(result.sent + result.handedOff + result.seeded + result.leftAlone, InfisicalKey.allNonSecret.count)
    }

    /// A project missing everything.  The retention arrives once, as this
    /// Mac's 4, through its own writer.  The six owned steps and the SSH host
    /// go to their writers, which run the launcher as the Mac's controls do.
    /// Every other setting gets its shipped default.
    func testPushSeedsAMissingSettingThroughItsOwnWriter() async throws {
        let f = try await makeFixture(secrets: [:], jsonRetireDays: 4)
        XCTAssertEqual(f.maintain.worktreeRetireMinDays, 4)

        let result = try await push(f)
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)

        XCTAssertEqual(written(f, retention), ["4"])
        XCTAssertEqual(f.client.secrets[retention], "4")
        XCTAssertEqual(result.handedOff, 8)  // six steps, the SSH host and the retention
        XCTAssertEqual(result.seeded, 28)
        XCTAssertEqual(result.sent, 0)
        XCTAssertEqual(result.leftAlone, 0)
        let launchedSteps = Set(f.launches.value.filter { $0.first == "--set-step" }.compactMap { $0.dropFirst().first })
        XCTAssertEqual(launchedSteps, ownedSteps)
        XCTAssertTrue(f.launches.value.contains(["--set-step", "coolify_remote", "off"]))
        XCTAssertTrue(f.launches.value.contains(["--set-coolify-host", ""]))
        let handedOffKeys = Set(ownedSteps.map { "\(InfisicalKey.maintainStepPrefix)\($0)" } + [InfisicalKey.maintainCoolifySshHost, retention])
        for key in InfisicalKey.allNonSecret where !handedOffKeys.contains(key) {
            XCTAssertEqual(f.client.secrets[key], InfisicalDefaults.values[key], key)
        }
    }

    /// A Settings window edit of a step 1 setting does not write through, so
    /// Push sends it, before its own refresh could reset it.  The other two
    /// match Infisical (`300.0` against `300`, and a fractional `2.5` that must
    /// not be rounded) and stay unsent.
    func testTheStepOneSettingsSendThisMacsValueOnlyWhenItDiffers() async throws {
        let f = try await makeFixture(secrets: [
            InfisicalKey.refreshInterval: "2.5",
            InfisicalKey.alertThresholdPercent: "300",
            InfisicalKey.alertSustainedMinutes: "5",
        ])
        let (store, defaults) = try makeStore(f)
        XCTAssertEqual(store.refreshInterval, 2.5)
        XCTAssertEqual(store.alertSustainedMinutes, 5)

        // The Settings window's path:  `@AppStorage` writes the defaults, and
        // `defaultsChanged` copies the value into the store without writing through.
        defaults.set(9, forKey: HogStore.Key.alertSustainedMinutes)
        for _ in 0..<200 where store.alertSustainedMinutes != 9 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(store.alertSustainedMinutes, 9)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(f.client.written.isEmpty)

        let result = try await store.pushToInfisical(expectedGeneration: f.infisical.connectionGeneration, regimen: { CleanRegimen() })
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)

        let stepOne: Set = [InfisicalKey.refreshInterval, InfisicalKey.alertThresholdPercent, InfisicalKey.alertSustainedMinutes]
        XCTAssertEqual(f.client.written.filter { stepOne.contains($0.key) }.map { "\($0.key)=\($0.value)" },
                       ["\(InfisicalKey.alertSustainedMinutes)=9"])
        XCTAssertEqual(f.client.secrets[InfisicalKey.alertSustainedMinutes], "9")
        XCTAssertEqual(store.alertSustainedMinutes, 9)
        XCTAssertEqual(store.refreshInterval, 2.5)
        XCTAssertEqual(result.sent, 1)
    }

    /// Before a first fetch this Mac's values are not edits, so Push does not
    /// send a step 1 setting over one Infisical holds.  It still seeds one
    /// Infisical is missing, after the read.
    func testAnUnfetchedCacheSendsNothingOverAValueInfisicalHolds() async throws {
        let f = try await makeFixture(secrets: [InfisicalKey.alertSustainedMinutes: "10"], refreshed: false)
        XCTAssertNil(f.infisical.lastRefresh)

        let result = try await push(f, currentValues: [
            InfisicalKey.alertSustainedMinutes: "5",
            InfisicalKey.refreshInterval: "5",
        ])
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)

        XCTAssertEqual(written(f, InfisicalKey.alertSustainedMinutes), [])
        XCTAssertEqual(f.client.secrets[InfisicalKey.alertSustainedMinutes], "10")
        XCTAssertEqual(written(f, InfisicalKey.refreshInterval), ["5"])
        XCTAssertEqual(result.sent, 1)
    }

    /// With no proof that Push read Infisical, a setting Infisical holds could
    /// look missing, so it seeds nothing.
    func testPushSeedsNothingWhenItCannotReadInfisical() async throws {
        let f = try await makeFixture(secrets: [:])
        f.client.failFetch = true
        do {
            _ = try await push(f)
            XCTFail("An unread Infisical must not be seeded")
        } catch let error as InfisicalSeedError {
            XCTAssertEqual(error, .couldNotRead(sentCurrentValues: 0))
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(f.client.written.isEmpty)
        XCTAssertTrue(f.launches.value.isEmpty)
        XCTAssertEqual(InfisicalSeed.failureMessage(for: InfisicalSeedError.couldNotRead(sentCurrentValues: 0)),
                       "Push failed: Infisical could not be read, so nothing was pushed.")
    }

    /// A step 1 value goes out before the read, so a failed read says how many
    /// went out and still seeds nothing else.
    func testAFailedReadAfterSendingAStepOneValueSaysWhatWentOut() async throws {
        let f = try await makeFixture(secrets: [InfisicalKey.alertSustainedMinutes: "5"])
        f.client.failFetch = true
        do {
            _ = try await push(f, currentValues: [InfisicalKey.alertSustainedMinutes: "9"])
            XCTFail("An unread Infisical must not be seeded")
        } catch let error as InfisicalSeedError {
            XCTAssertEqual(error, .couldNotRead(sentCurrentValues: 1))
            XCTAssertTrue(InfisicalSeed.failureMessage(for: error).hasPrefix("Sent this Mac's value for 1 setting"))
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(f.client.written.map { "\($0.key)=\($0.value)" }, ["\(InfisicalKey.alertSustainedMinutes)=9"])
        XCTAssertTrue(f.launches.value.isEmpty)
    }

    /// A write that fails partway reports what already went out.
    func testAFailureAfterSeedingSaysWhatWentOut() async throws {
        let f = try await makeFixture(secrets: [:])
        let gate = SeedGate<Void>(expectation(description: "Seed write held"))
        f.client.holdKey = InfisicalKey.reclaimCriticalFreeGb
        f.client.gate = gate

        let pushing = Task { try await self.push(f) }
        await fulfillment(of: [gate.entered], timeout: 5)
        gate.finish(.failure(InfisicalError.httpStatus(500, "")))
        do {
            _ = try await pushing.value
            XCTFail("A failed write must stop Push")
        } catch let error as InfisicalSeedError {
            guard case .stopped(let done, _) = error else { return XCTFail("\(error)") }
            // The four keys before the held one have no writer in this fixture.
            XCTAssertEqual(done, "Seeded 4 missing settings.")
            XCTAssertTrue(InfisicalSeed.failureMessage(for: error).hasPrefix("Push stopped: "))
            XCTAssertTrue(InfisicalSeed.failureMessage(for: error).hasSuffix(".\u{00A0} Seeded 4 missing settings."))
        }
    }

    /// The SSH host changes only once a save lands, so a save still in flight
    /// when Push hands the host off is re-sent, not replaced by the older host.
    func testPushResendsAHostSaveThatIsStillInFlight() async throws {
        let host = InfisicalKey.maintainCoolifySshHost
        let f = try await makeFixture(secrets: [:])
        let gate = SeedGate<Void>(expectation(description: "Host save held"))
        f.client.holdKey = host
        f.client.gate = gate
        f.maintain.setCoolifyHost("host.invalid")
        await fulfillment(of: [gate.entered], timeout: 5)

        _ = try await push(f)
        gate.finish(.success(()))
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)
        try await waitForRetentionSave(f)

        XCTAssertEqual(written(f, host).last, "host.invalid")
        XCTAssertFalse(written(f, host).contains(""))
        XCTAssertEqual(f.client.secrets[host], "host.invalid")
        XCTAssertEqual(f.launches.value.filter { $0.first == "--set-coolify-host" }, [["--set-coolify-host", "host.invalid"]])
    }

    /// A newer toggle of a step waits for the older save of that step, so the
    /// older value cannot land last.  The older save, already under way, still
    /// runs its launcher, so `config.json` follows each value Infisical took.
    func testAStepToggleWaitsForTheOlderSaveOfThatStep() async throws {
        let key = InfisicalKey.maintainStepXcodeDerivedData
        let f = try await makeFixture(secrets: [:])
        let gate = SeedGate<Void>(expectation(description: "Older toggle held"))
        f.client.holdKey = key
        f.client.gate = gate
        f.maintain.setStepEnabled("xcode_derived_data", enabled: false)
        await fulfillment(of: [gate.entered], timeout: 5)
        f.maintain.setStepEnabled("xcode_derived_data", enabled: true)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(written(f, key), [])

        gate.finish(.success(()))
        for _ in 0..<300 where !f.launches.value.contains(["--set-step", "xcode_derived_data", "on"]) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(written(f, key), ["false", "true"])
        XCTAssertEqual(f.client.secrets[key], "true")
        XCTAssertEqual(f.launches.value.filter { $0.first == "--set-step" },
                       [["--set-step", "xcode_derived_data", "off"], ["--set-step", "xcode_derived_data", "on"]])
        XCTAssertTrue(f.maintain.isStepEnabled("xcode_derived_data"))
    }

    /// When the newer toggle's write fails, `config.json` still matches what
    /// Infisical took from the older one, and the toggle shows that value.
    func testAFailedNewerToggleLeavesConfigMatchingInfisical() async throws {
        let key = InfisicalKey.maintainStepXcodeDerivedData
        let f = try await makeFixture(secrets: [:])
        let gate = SeedGate<Void>(expectation(description: "Older toggle held"))
        f.client.holdKey = key
        f.client.gate = gate
        f.maintain.setStepEnabled("xcode_derived_data", enabled: false)
        await fulfillment(of: [gate.entered], timeout: 5)
        f.client.failKey = key
        f.maintain.setStepEnabled("xcode_derived_data", enabled: true)

        gate.finish(.success(()))
        for _ in 0..<300 where f.maintain.lastError == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(f.maintain.lastError)
        XCTAssertEqual(written(f, key), ["false"])
        XCTAssertEqual(f.client.secrets[key], "false")
        XCTAssertEqual(f.launches.value.filter { $0.first == "--set-step" }, [["--set-step", "xcode_derived_data", "off"]])
        XCTAssertFalse(f.maintain.isStepEnabled("xcode_derived_data"))
    }

    /// Another step's finished save reloads the toggles from disk and the
    /// cache, which drops a toggle still being saved.  Push's hand-off must
    /// still send the value the owner asked for.
    func testPushHandsOffTheStepValueStillBeingSaved() async throws {
        let key = InfisicalKey.maintainStepCleanmymacCli
        let f = try await makeFixture(secrets: [:])
        let gate = SeedGate<Void>(expectation(description: "Toggle held"))
        f.client.holdKey = key
        f.client.gate = gate
        f.maintain.setStepEnabled("cleanmymac_cli", enabled: true)
        await fulfillment(of: [gate.entered], timeout: 5)

        f.maintain.setStepEnabled("npm_cache", enabled: false)
        for _ in 0..<300 where !f.launches.value.contains(["--set-step", "npm_cache", "off"]) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await Task.sleep(nanoseconds: 50_000_000)
        // The reload put the shipped default (off) back on screen.
        XCTAssertFalse(f.maintain.isStepEnabled("cleanmymac_cli"))

        _ = try await push(f)
        gate.finish(.success(()))
        let on = ["--set-step", "cleanmymac_cli", "on"]
        for _ in 0..<300 where f.launches.value.filter({ $0 == on }).count < 2 {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        try await waitForRetentionSave(f)

        XCTAssertEqual(written(f, key), ["true", "true"])
        XCTAssertEqual(f.client.secrets[key], "true")
        XCTAssertFalse(f.launches.value.contains(["--set-step", "cleanmymac_cli", "off"]))
    }

    /// Each regimen field seeds its own key, through HogStore's mapping.
    func testPushSeedsEachMissingRegimenSettingFromItsOwnField() async throws {
        let f = try await makeFixture(secrets: [:])
        let store = try makeStore(f).store
        var regimen = CleanRegimen()
        regimen.intervalHours = 6
        regimen.targetsPerChunk = 4
        regimen.chunkPauseSeconds = 7.5
        regimen.pressuredTargetsPerChunk = 9
        regimen.pressuredChunkPauseSeconds = 12
        regimen.expensiveTierFreeGB = 55

        _ = try await store.pushToInfisical(expectedGeneration: f.infisical.connectionGeneration, regimen: { regimen })
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)

        XCTAssertEqual(written(f, InfisicalKey.regimenIntervalHours), ["6"])
        XCTAssertEqual(written(f, InfisicalKey.regimenTargetsPerChunk), ["4"])
        XCTAssertEqual(written(f, InfisicalKey.regimenChunkPauseSeconds), ["7.5"])
        XCTAssertEqual(written(f, InfisicalKey.regimenPressuredTargetsPerChunk), ["9"])
        XCTAssertEqual(written(f, InfisicalKey.regimenPressuredChunkPauseSeconds), ["12"])
        XCTAssertEqual(written(f, InfisicalKey.regimenExpensiveTierFreeGb), ["55"])
    }

    /// A missing regimen setting is seeded with this Mac's local value, which
    /// is what the app uses while Infisical lacks it; a held one is left alone.
    func testAMissingRegimenSettingIsSeededWithThisMacsValue() async throws {
        let f = try await makeFixture(secrets: [InfisicalKey.regimenTargetsPerChunk: "7"])
        _ = try await push(f, localFallbacks: [
            InfisicalKey.regimenIntervalHours: "4",
            InfisicalKey.regimenTargetsPerChunk: "9",
        ])
        try await waitForRetentionSave(f)
        try await waitForHandedOffSaves(f, steps: ownedSteps.count)

        XCTAssertEqual(written(f, InfisicalKey.regimenIntervalHours), ["4"])
        XCTAssertEqual(written(f, InfisicalKey.regimenTargetsPerChunk), [])
        XCTAssertEqual(f.client.secrets[InfisicalKey.regimenTargetsPerChunk], "7")
    }

    func testTheSummaryUsesNonBreakingSentenceGaps() {
        let summary = InfisicalSeed.Result(sent: 1, handedOff: 2, seeded: 3, leftAlone: 4).summary
        XCTAssertTrue(summary.contains(".\u{00A0} "))
        XCTAssertFalse(summary.contains(".  "))
        XCTAssertEqual(InfisicalSeed.Result(leftAlone: 36).summary,
                       "Infisical already holds every setting, so nothing was pushed.")
        XCTAssertTrue(InfisicalSeed.sameValue("300", "300.0"))
        XCTAssertFalse(InfisicalSeed.sameValue("300", "301"))
        XCTAssertFalse(InfisicalSeed.sameValue("true", "false"))
        XCTAssertEqual(HogStore.infisicalNumber(5), "5")
        XCTAssertEqual(HogStore.infisicalNumber(2.5), "2.5")
    }
}
