import XCTest
@testable import HogHunter

/// The fixture's project.  Synthetic, like every value in this file.
private let orderProject = "00000000-5555-6666-7777-888888888888"

/// A fake Infisical for the write-order races (HH-272, HH-273).  A fetch can
/// be parked after it has read, so a write can land between the read and the
/// cache replace, the way a slow request would.  The next write of one chosen
/// key can be held the same way.  It answers as a scoped service token that
/// reads and writes `/` in `prod`.  Synthetic values only; no URLSession and
/// no Keychain.
@MainActor
private final class OrderClient: InfisicalServing {
    var secrets: [String: String] = [:]
    var written: [(key: String, value: String)] = []
    /// The next fetch reads Infisical, then waits here before it answers.
    var fetchGate: OrderGate<Void>?
    /// The next write of `holdKey` waits here before it lands.
    var holdKey: String?
    var writeGate: OrderGate<Void>?

    func login(clientId: String, clientSecret: String) async throws -> String {
        XCTFail("A service-token connection never logs in")
        throw InfisicalError.invalidScope
    }

    func tokenMetadata(token: String) async throws -> InfisicalTokenMetadata {
        InfisicalTokenMetadata(projectId: orderProject, scopes: [.init(environment: "prod", secretPath: "/")],
                               permissions: ["read", "write"])
    }

    func fetchSecrets(accessToken: String, environment: String, projectId: String) async throws -> [String: String] {
        let read = secrets
        if let gate = fetchGate {
            fetchGate = nil
            try await gate.wait()
        }
        return read
    }

    func upsertSecret(accessToken: String, environment: String, key: String, value: String, projectId: String) async throws {
        if key == holdKey, let gate = writeGate {
            holdKey = nil
            writeGate = nil
            try await gate.wait()
        }
        written.append((key, value))
        secrets[key] = value
    }
}

/// The same gate as `InfisicalProjectSelectionTests.ProjectGate`.
@MainActor
private final class OrderGate<Value> {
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

/// HH-272:  a Settings window edit of Active Refresh, CPU Above or the alert's
/// minutes writes through to Infisical.  HH-273:  a refresh that overlaps a
/// save does not put the older value back, in the cache or in the store.
@MainActor
final class InfisicalWriteOrderTests: XCTestCase {
    private struct Fixture {
        let client: OrderClient
        let infisical: InfisicalSettings
        let cache: InfisicalStore
        let maintain: MaintainStore
        let directory: URL
    }

    private let threshold = InfisicalKey.alertThresholdPercent
    private let interval = InfisicalKey.refreshInterval
    private let webhook = InfisicalKey.alertWebhookURL

    private func makeFixture(secrets: [String: String]) async throws -> Fixture {
        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter-order-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let client = OrderClient()
        client.secrets = secrets
        let cache = InfisicalStore()
        let infisical = InfisicalSettings(
            client: client,
            store: cache,
            credentialProvider: {
                InfisicalCredential(
                    clientId: "", clientSecret: "", projectId: orderProject, mode: .serviceTokens, secretPath: "/",
                    serviceTokens: [InfisicalServiceToken(projectId: orderProject, secretPath: "/",
                                                          token: "synthetic-order-token", reads: true, writes: true)]
                )
            }
        )
        await infisical.refresh()
        XCTAssertTrue(infisical.isConfigured)
        XCTAssertNotNil(infisical.lastRefresh)

        // No test here runs Maintain; the launcher only keeps a stray call off the real script.
        let maintain = MaintainStore(
            supportDirectory: directory,
            repoRoot: directory,
            launcher: { _ in true },
            infisical: infisical,
            infisicalStore: cache
        )
        return Fixture(client: client, infisical: infisical, cache: cache, maintain: maintain, directory: directory)
    }

    private func configRetireDays(_ f: Fixture) throws -> Int? {
        let data = try Data(contentsOf: f.directory.appendingPathComponent("config.json"))
        let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        return (json?["lanes"] as? [String: Any])?["retire_min_days"] as? Int
    }

    /// A store on the fixture's Infisical, with defaults of its own.
    private func makeStore(_ f: Fixture) throws -> (store: HogStore, defaults: UserDefaults) {
        let suite = "hoghunter.tests.order.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
        let store = HogStore(historyURL: isolatedHistoryURL(), defaults: defaults, infisical: f.infisical, maintain: f.maintain, startImmediately: false)
        return (store, defaults)
    }

    private func written(_ f: Fixture, _ key: String) -> [String] {
        f.client.written.filter { $0.key == key }.map { $0.value }
    }

    /// Polls for up to five seconds.
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        for _ in 0..<500 where !condition() {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(condition(), what)
    }

    // MARK: - HH-273, the cache

    /// The fetch reads 30, the save of 40 lands, then the fetch answers.  The
    /// cache keeps 40, and only for that refresh:  the next one takes what
    /// Infisical holds.
    func testARefreshThatOverlapsASaveKeepsTheSavedValue() async throws {
        let key = InfisicalKey.reclaimCriticalFreeGb
        let f = try await makeFixture(secrets: [key: "30"])
        let gate = OrderGate<Void>(expectation(description: "Fetch read and parked"))
        f.client.fetchGate = gate
        let refreshing = Task { await f.infisical.refresh() }
        await fulfillment(of: [gate.entered], timeout: 5)

        try await f.infisical.set("40", forKey: key, expectedGeneration: f.infisical.connectionGeneration)
        XCTAssertEqual(f.cache.string(for: key), "40")

        gate.finish(.success(()))
        await refreshing.value
        XCTAssertNil(f.infisical.lastError)
        // Before HH-273 the fetch's 30, read before the save landed, replaced it.
        XCTAssertEqual(f.cache.string(for: key), "40")
        XCTAssertEqual(f.client.secrets[key], "40")

        f.client.secrets[key] = "50"
        await f.infisical.refresh()
        XCTAssertEqual(f.cache.string(for: key), "50")
    }

    /// Keeping a saved value never keeps a key Infisical no longer holds.
    func testARefreshThatOverlapsASaveStillDropsADeletedKey() async throws {
        let saved = InfisicalKey.reclaimCriticalFreeGb
        let deleted = InfisicalKey.alertSustainedMinutes
        let f = try await makeFixture(secrets: [saved: "30", deleted: "10"])
        XCTAssertEqual(f.cache.string(for: deleted), "10")
        f.client.secrets.removeValue(forKey: deleted)

        let gate = OrderGate<Void>(expectation(description: "Fetch read and parked"))
        f.client.fetchGate = gate
        let refreshing = Task { await f.infisical.refresh() }
        await fulfillment(of: [gate.entered], timeout: 5)
        try await f.infisical.set("40", forKey: saved, expectedGeneration: f.infisical.connectionGeneration)
        gate.finish(.success(()))
        await refreshing.value

        XCTAssertEqual(f.cache.string(for: saved), "40")
        XCTAssertNil(f.cache.string(for: deleted))
    }

    // MARK: - HH-273, the store

    /// CPU Above is set to 450 while Infisical holds 300.  A refresh that
    /// reads Infisical before the write lands must not put 300 back.
    func testARefreshDuringAKnobWriteDoesNotRevertTheStore() async throws {
        let f = try await makeFixture(secrets: [threshold: "300"])
        let store = try makeStore(f).store
        XCTAssertEqual(store.alertThresholdPercent, 300)
        let gate = OrderGate<Void>(expectation(description: "Threshold write held"))
        f.client.holdKey = threshold
        f.client.writeGate = gate

        store.alertThresholdPercent = 450
        await fulfillment(of: [gate.entered], timeout: 5)
        await f.infisical.refresh()
        XCTAssertEqual(store.alertThresholdPercent, 450)

        gate.finish(.success(()))
        try await waitUntil("The held write landed") { !self.written(f, self.threshold).isEmpty }
        await f.infisical.refresh()
        XCTAssertEqual(store.alertThresholdPercent, 450)
        XCTAssertEqual(f.client.secrets[threshold].flatMap(Double.init), 450)
    }

    /// Clearing the webhook writes an empty value.  A refresh that read the
    /// old address before that write landed must not bring it back.
    func testAClearedWebhookStaysClearedThroughAnOverlappingRefresh() async throws {
        let address = "https://hooks.invalid/synthetic"
        let f = try await makeFixture(secrets: [webhook: address])
        let store = try makeStore(f).store
        XCTAssertEqual(store.alertWebhookURL, address)
        let gate = OrderGate<Void>(expectation(description: "Webhook write held"))
        f.client.holdKey = webhook
        f.client.writeGate = gate

        store.alertWebhookURL = ""
        await fulfillment(of: [gate.entered], timeout: 5)
        await f.infisical.refresh()
        XCTAssertEqual(store.alertWebhookURL, "")

        gate.finish(.success(()))
        try await waitUntil("The cleared webhook was written") { self.written(f, self.webhook) == [""] }
        await f.infisical.refresh()
        XCTAssertEqual(store.alertWebhookURL, "")
        XCTAssertEqual(f.client.secrets[webhook], "")
    }

    // MARK: - HH-272

    /// The Settings window writes through `@AppStorage`.  Each edit reaches
    /// Infisical, and edits made close together send only the latest value.
    func testASettingsWindowEditWritesThroughWithItsLatestValue() async throws {
        let f = try await makeFixture(secrets: [:])
        let (store, defaults) = try makeStore(f)
        XCTAssertEqual(store.alertThresholdPercent, 300)

        defaults.set(400.0, forKey: HogStore.Key.alertThresholdPercent)
        // Yield rather than sleep, so the 450 edit is queued right after the
        // 400 is picked up, well inside the 400's 300 ms wait.
        let pickup = Date().addingTimeInterval(5)
        while store.alertThresholdPercent != 400, Date() < pickup { await Task.yield() }
        XCTAssertEqual(store.alertThresholdPercent, 400)
        defaults.set(450.0, forKey: HogStore.Key.alertThresholdPercent)
        defaults.set(7.0, forKey: HogStore.Key.refreshInterval)
        defaults.set(12, forKey: HogStore.Key.alertSustainedMinutes)

        try await waitUntil("The edits reached Infisical") {
            !self.written(f, self.threshold).isEmpty && !self.written(f, self.interval).isEmpty
                && !self.written(f, InfisicalKey.alertSustainedMinutes).isEmpty
        }
        // Past another debounce, in case a second write were on its way.
        try await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(written(f, threshold), ["450"])
        XCTAssertEqual(written(f, interval), ["7"])
        XCTAssertEqual(written(f, InfisicalKey.alertSustainedMinutes), ["12"])
        XCTAssertEqual(store.alertThresholdPercent, 450)
        XCTAssertEqual(store.refreshInterval, 7)
        XCTAssertEqual(store.alertSustainedMinutes, 12)
        XCTAssertEqual(f.cache.string(for: threshold), "450")
    }

    /// A refresh can be applied after `@AppStorage` has written an edit and
    /// before the store has picked it up.  The edit must survive the apply,
    /// even over the value Infisical holds, and still reach Infisical.
    func testAnApplyBeforeTheEditIsPickedUpKeepsTheEdit() async throws {
        let f = try await makeFixture(secrets: [threshold: "300"])
        let (store, defaults) = try makeStore(f)
        XCTAssertEqual(store.alertThresholdPercent, 300)

        defaults.set(450.0, forKey: HogStore.Key.alertThresholdPercent)
        NotificationCenter.default.post(name: .infisicalSettingsDidRefresh, object: f.infisical)
        XCTAssertEqual(store.alertThresholdPercent, 450)
        XCTAssertEqual(defaults.double(forKey: HogStore.Key.alertThresholdPercent), 450)

        try await waitUntil("The edit reached Infisical") { !self.written(f, self.threshold).isEmpty }
        XCTAssertEqual(written(f, threshold), ["450"])
        XCTAssertEqual(store.alertThresholdPercent, 450)
    }

    // MARK: - Write chains

    /// The write of 400 is out when 450 and then 500 are made inside one
    /// wait.  The 450 is dropped, and the 500 must wait for the 400, so the
    /// latest value lands last.
    func testTwoQuickEditsAfterAWriteHasStartedLandAfterIt() async throws {
        let f = try await makeFixture(secrets: [:])
        let store = try makeStore(f).store
        let gate = OrderGate<Void>(expectation(description: "First write held"))
        f.client.holdKey = threshold
        f.client.writeGate = gate

        store.alertThresholdPercent = 400
        await fulfillment(of: [gate.entered], timeout: 5)
        store.alertThresholdPercent = 450
        store.alertThresholdPercent = 500
        // Past the 500's wait.  A write that overtook the held one lands here.
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(written(f, threshold), [])

        gate.finish(.success(()))
        try await waitUntil("Both writes landed") { self.written(f, self.threshold).count >= 2 }
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(written(f, threshold), ["400", "500"])
        XCTAssertEqual(f.client.secrets[threshold], "500")
        XCTAssertEqual(f.cache.string(for: threshold), "500")
        XCTAssertEqual(store.alertThresholdPercent, 500)
    }

    /// The same for the merged worktree retention (HH-271's chain):  a save
    /// cancelled during its wait still waits for the save that is out, so
    /// Infisical and `config.json` end on the latest value.
    func testTwoQuickRetentionSavesAfterOneHasStartedLandAfterIt() async throws {
        let retention = InfisicalKey.maintainJanitorRetireMinDays
        let f = try await makeFixture(secrets: [:])
        let gate = OrderGate<Void>(expectation(description: "First save held"))
        f.client.holdKey = retention
        f.client.writeGate = gate

        f.maintain.worktreeRetireMinDays = 4
        f.maintain.saveWorktreeRetireMinDays()
        await fulfillment(of: [gate.entered], timeout: 5)
        f.maintain.worktreeRetireMinDays = 5
        f.maintain.saveWorktreeRetireMinDays()
        f.maintain.worktreeRetireMinDays = 6
        f.maintain.saveWorktreeRetireMinDays()
        try await Task.sleep(nanoseconds: 700_000_000)
        XCTAssertEqual(written(f, retention), [])

        gate.finish(.success(()))
        try await waitUntil("The last save finished") {
            f.maintain.worktreeRetireDaysPersisted && self.written(f, retention).count >= 2
        }
        XCTAssertEqual(written(f, retention), ["4", "6"])
        XCTAssertEqual(f.client.secrets[retention], "6")
        XCTAssertEqual(f.maintain.worktreeRetireMinDays, 6)
        XCTAssertEqual(try configRetireDays(f), 6)
    }

    /// A value Infisical holds that is not a finite number is ignored, not
    /// applied (it used to trap converting to `Int`).
    func testANonFiniteValueFromInfisicalIsIgnored() async throws {
        let f = try await makeFixture(secrets: [interval: "inf", threshold: "inf"])
        let store = try makeStore(f).store
        XCTAssertEqual(store.refreshInterval, 5)
        XCTAssertEqual(store.alertThresholdPercent, 300)
        XCTAssertTrue(f.client.written.isEmpty)
    }
}
