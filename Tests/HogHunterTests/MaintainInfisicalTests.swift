import XCTest
@testable import HogHunter

/// The Maintain tab's step toggles and remote server host against an Infisical
/// that is configured.  Everything is stubbed: no network, no Keychain, no
/// real script.  The store is handed its own `InfisicalSettings` and cache, so
/// nothing here touches the app's shared instances.

/// A stub Infisical that serves `secrets` and records or refuses writes.
@MainActor
private final class MaintainInfisicalClient: InfisicalServing {
    var secrets: [String: String] = [:]
    var failWrites = false
    var written: [(key: String, value: String)] = []

    func login(clientId: String, clientSecret: String) async throws -> String { "synthetic-token" }

    func fetchSecrets(accessToken: String, environment: String, projectId: String) async throws -> [String: String] {
        secrets
    }

    func upsertSecret(accessToken: String, environment: String, key: String, value: String, projectId: String) async throws {
        if failWrites { throw InfisicalError.httpStatus(500, "") }
        written.append((key, value))
    }
}

@MainActor
private struct ConfiguredMaintain {
    let store: MaintainStore
    let directory: URL
    let infisical: InfisicalSettings
    let cache: InfisicalStore
    let client: MaintainInfisicalClient
    let launches: CompanionLocked<[[String]]>
}

@MainActor
final class MaintainInfisicalTests: XCTestCase {
    private func temporaryDirectory() throws -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter-maintain-infisical-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    /// A MaintainStore whose Infisical is configured (the stub answered a
    /// refresh) and whose `config.json` holds `jsonSteps`.
    private func makeConfiguredMaintain(
        secrets: [String: String],
        jsonSteps: [String: Bool] = [:],
        jsonRetireDays: Any? = nil
    ) async throws -> ConfiguredMaintain {
        let directory = try temporaryDirectory()
        if !jsonSteps.isEmpty || jsonRetireDays != nil {
            let steps = jsonSteps.mapValues { ["enabled": $0] }
            var json: [String: Any] = ["steps": steps]
            if let jsonRetireDays { json["lanes"] = ["retire_min_days": jsonRetireDays] }
            let data = try JSONSerialization.data(withJSONObject: json)
            try data.write(to: directory.appendingPathComponent("config.json"))
        }

        let client = MaintainInfisicalClient()
        client.secrets = secrets
        let cache = InfisicalStore()
        let infisical = InfisicalSettings(
            client: client,
            store: cache,
            credentialProvider: {
                InfisicalCredential(clientId: "id", clientSecret: "secret", projectId: "00000000-1111-2222-3333-444444444444", mode: .machineIdentity)
            }
        )
        await infisical.refresh()
        XCTAssertTrue(infisical.isConfigured)

        let launches = CompanionLocked<[[String]]>([])
        let store = MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { arguments in
                launches.value.append(arguments)
                return true
            },
            infisical: infisical,
            infisicalStore: cache
        )
        return ConfiguredMaintain(store: store, directory: directory, infisical: infisical, cache: cache, client: client, launches: launches)
    }

    // MARK: - Reading

    func testInfisicalOverridesTheLocalStepToggles() async throws {
        let key = InfisicalKey.maintainStepShutdownSimulators
        // The local config says on; Infisical says off.  Infisical wins.
        let overridden = try await makeConfiguredMaintain(
            secrets: [key: "false"],
            jsonSteps: ["shutdown_simulators": true, "xcode_derived_data": false]
        )
        XCTAssertEqual(overridden.store.stepToggles["shutdown_simulators"], false)
        // A step Infisical does not carry keeps the local value.
        XCTAssertEqual(overridden.store.stepToggles["xcode_derived_data"], false)
        // A step neither carries keeps its built-in default.
        XCTAssertEqual(overridden.store.stepToggles["npm_cache"], true)

        // Infisical on, local off: Infisical still wins.
        let enabled = try await makeConfiguredMaintain(
            secrets: [key: "true"],
            jsonSteps: ["shutdown_simulators": false]
        )
        XCTAssertEqual(enabled.store.stepToggles["shutdown_simulators"], true)
    }

    func testTheInfisicalCacheIsNotConsultedUntilTheSettingsAreConfigured() throws {
        let directory = try temporaryDirectory()
        let cache = InfisicalStore(initial: [InfisicalKey.maintainStepShutdownSimulators: "false"])
        let infisical = InfisicalSettings(client: MaintainInfisicalClient(), store: cache, credentialProvider: { nil })
        let store = MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { _ in true },
            infisical: infisical,
            infisicalStore: cache
        )
        XCTAssertFalse(infisical.isConfigured)
        // Defaults: shutdown_simulators is off (owner, Dec 25, 2026).
        XCTAssertEqual(store.stepToggles["shutdown_simulators"], false)
    }

    func testAFreshInstallKeepsBothSimulatorStepsOff() throws {
        // The app's list mirrors DEFAULT_OFF_STEPS in scripts/vacuum/config.py.  A step missing
        // from it seeds as on, and Push would then write that on value back to Infisical
        // (owner, Dec 25, 2026).
        XCTAssertTrue(MaintainStore.defaultOffSteps.isSuperset(of: ["core_simulator_caches", "shutdown_simulators"]))
        let directory = try temporaryDirectory()
        let cache = InfisicalStore(initial: [:])
        let infisical = InfisicalSettings(client: MaintainInfisicalClient(), store: cache, credentialProvider: { nil })
        let store = MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { _ in true },
            infisical: infisical,
            infisicalStore: cache
        )
        XCTAssertFalse(store.isStepEnabled("shutdown_simulators"))
        XCTAssertFalse(store.isStepEnabled("core_simulator_caches"))
    }

    func testMergedWorktreeRetentionUsesInfisicalThenConfigFallback() async throws {
        let key = InfisicalKey.maintainJanitorRetireMinDays
        let overridden = try await makeConfiguredMaintain(
            secrets: [key: "3"], jsonRetireDays: 9
        )
        XCTAssertEqual(overridden.store.worktreeRetireMinDays, 3)

        let localFallback = try await makeConfiguredMaintain(secrets: [:], jsonRetireDays: 5)
        XCTAssertEqual(localFallback.store.worktreeRetireMinDays, 5)

        // A value the parser refuses falls back to the shipped floor, which is
        // the same three days the repository policy carries, not a number of
        // its own.
        let booleanConfig = try await makeConfiguredMaintain(secrets: [:], jsonRetireDays: false)
        XCTAssertEqual(booleanConfig.store.worktreeRetireMinDays, 3)
        let fractionalConfig = try await makeConfiguredMaintain(secrets: [:], jsonRetireDays: 3.5)
        XCTAssertEqual(fractionalConfig.store.worktreeRetireMinDays, 3)

        let invalidInfisical = try await makeConfiguredMaintain(
            secrets: [key: "91"], jsonRetireDays: 5
        )
        XCTAssertEqual(invalidInfisical.store.worktreeRetireMinDays, 3)
    }

    // MARK: - Writing

    func testAStepToggleWritesThroughToInfisicalAndThenTheLauncher() async throws {
        let key = InfisicalKey.maintainStepShutdownSimulators
        let setup = try await makeConfiguredMaintain(secrets: [key: "true"])
        XCTAssertEqual(setup.store.stepToggles["shutdown_simulators"], true)

        setup.store.setStepEnabled("shutdown_simulators", enabled: false)
        for _ in 0..<200 where setup.launches.value.isEmpty { try await Task.sleep(nanoseconds: 10_000_000) }

        XCTAssertEqual(setup.client.written.map { $0.key }, [key])
        XCTAssertEqual(setup.client.written.map { $0.value }, ["false"])
        XCTAssertEqual(setup.launches.value, [["--set-step", "shutdown_simulators", "off"]])
        XCTAssertEqual(setup.cache.string(for: key), "false")
        XCTAssertEqual(setup.store.stepToggles["shutdown_simulators"], false)
        XCTAssertNil(setup.store.lastError)
    }

    func testAFailedInfisicalWriteIsAFailedStepSave() async throws {
        let key = InfisicalKey.maintainStepShutdownSimulators
        let setup = try await makeConfiguredMaintain(secrets: [key: "true"])
        setup.client.failWrites = true

        setup.store.setStepEnabled("shutdown_simulators", enabled: false)
        for _ in 0..<200 where setup.store.lastError == nil { try await Task.sleep(nanoseconds: 10_000_000) }

        // The owner is told, the toggle goes back to what Infisical still holds,
        // the cache is untouched, and the script was never asked to save it.
        let message = try XCTUnwrap(setup.store.lastError)
        XCTAssertTrue(message.contains("Could not save that step setting to Infisical"), message)
        XCTAssertTrue(message.contains("\u{00A0}"), message)
        XCTAssertFalse(message.contains(".  "), message)
        XCTAssertEqual(setup.store.stepToggles["shutdown_simulators"], true)
        XCTAssertEqual(setup.cache.string(for: key), "true")
        XCTAssertTrue(setup.client.written.isEmpty)
        XCTAssertTrue(setup.launches.value.isEmpty)
    }

    func testAFailedInfisicalWriteIsAFailedHostSave() async throws {
        let key = InfisicalKey.maintainCoolifySshHost
        let setup = try await makeConfiguredMaintain(secrets: [key: "old-host"])
        XCTAssertEqual(setup.store.coolifyHost, "old-host")
        setup.client.failWrites = true

        setup.store.setCoolifyHost("new-host")
        for _ in 0..<200 where setup.store.lastError == nil { try await Task.sleep(nanoseconds: 10_000_000) }

        let message = try XCTUnwrap(setup.store.lastError)
        XCTAssertTrue(message.contains("Could not save the remote server SSH host to Infisical"), message)
        XCTAssertEqual(setup.store.coolifyHost, "old-host")
        XCTAssertEqual(setup.cache.string(for: key), "old-host")
        XCTAssertTrue(setup.launches.value.isEmpty)
    }

    func testRetentionWritesInfisicalBeforeMirroringConfig() async throws {
        let key = InfisicalKey.maintainJanitorRetireMinDays
        let setup = try await makeConfiguredMaintain(secrets: [key: "7"])
        setup.store.worktreeRetireMinDays = 3
        setup.store.saveWorktreeRetireMinDays()
        for _ in 0..<200 where !setup.store.worktreeRetireDaysPersisted {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(setup.client.written.map { $0.key }, [key])
        XCTAssertEqual(setup.client.written.map { $0.value }, ["3"])
        XCTAssertEqual(setup.cache.string(for: key), "3")
        let data = try Data(contentsOf: setup.directory.appendingPathComponent("config.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let lanes = try XCTUnwrap(json["lanes"] as? [String: Any])
        XCTAssertEqual(lanes["retire_min_days"] as? Int, 3)
        XCTAssertNil(setup.store.lastError)
    }

    func testFailedRetentionWriteDoesNotChangeConfig() async throws {
        let key = InfisicalKey.maintainJanitorRetireMinDays
        let setup = try await makeConfiguredMaintain(secrets: [key: "7"], jsonRetireDays: 7)
        setup.client.failWrites = true
        setup.store.worktreeRetireMinDays = 3
        setup.store.saveWorktreeRetireMinDays()
        for _ in 0..<200 where setup.store.lastError == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }

        XCTAssertEqual(setup.store.worktreeRetireMinDays, 7)
        XCTAssertEqual(setup.cache.string(for: key), "7")
        XCTAssertTrue(setup.client.written.isEmpty)
        XCTAssertEqual(setup.launches.value, [])
        let data = try Data(contentsOf: setup.directory.appendingPathComponent("config.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let lanes = try XCTUnwrap(json["lanes"] as? [String: Any])
        XCTAssertEqual(lanes["retire_min_days"] as? Int, 7)
    }

    func testRapidRetentionEditsWriteOnlyTheSettledValue() async throws {
        let key = InfisicalKey.maintainJanitorRetireMinDays
        let setup = try await makeConfiguredMaintain(secrets: [key: "7"])
        for days in [6, 5, 4, 3] {
            setup.store.worktreeRetireMinDays = days
            setup.store.saveWorktreeRetireMinDays()
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertTrue(setup.client.written.isEmpty)
        for _ in 0..<200 where !setup.store.worktreeRetireDaysPersisted {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertEqual(setup.client.written.map { $0.value }, ["3"])
        XCTAssertEqual(setup.cache.string(for: key), "3")
    }

    func testAnOutOfRangeRetentionFallsBackToTheShippedDefaultAndWritesNothing() async throws {
        // HH-270: the fallback used to be 7 while the shipped default is 3.
        let setup = try await makeConfiguredMaintain(secrets: [:], jsonRetireDays: 5)
        XCTAssertEqual(setup.store.worktreeRetireMinDays, 5)
        for bad in [0, 91, -3] {
            setup.store.worktreeRetireMinDays = bad
            setup.store.saveWorktreeRetireMinDays()
            XCTAssertEqual(setup.store.worktreeRetireMinDays, MaintainDefaults.worktreeRetireMinDays, "\(bad)")
        }
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(setup.client.written.isEmpty)
        let json = try JSONSerialization.jsonObject(
            with: Data(contentsOf: setup.directory.appendingPathComponent("config.json"))) as? [String: Any]
        XCTAssertEqual((json?["lanes"] as? [String: Any])?["retire_min_days"] as? Int, 5)
    }

    func testNoncanonicalRetentionStringsFailSafe() async throws {
        for value in ["03", " 3 ", "3.0", "²", "٣"] {
            let setup = try await makeConfiguredMaintain(secrets: [:], jsonRetireDays: value)
            XCTAssertEqual(setup.store.worktreeRetireMinDays, 3, value)
        }
    }
}
