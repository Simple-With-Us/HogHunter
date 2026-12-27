import AppKit
import Combine
import Darwin
import Foundation
import ServiceManagement

/// Everything the panel binds to.
///
/// The store lives on the main actor, but nothing expensive happens there: a
/// serial utility queue owns the sampler and the history database, and results
/// hop back to the main actor to be turned into rows.  A tick that fires while
/// the previous one is still running is skipped rather than queued, so a busy
/// machine cannot make Hog Hunter the hog.
@MainActor
final class HogStore: ObservableObject {
    // MARK: - Published state

    @Published private(set) var pulse = MachinePulse.empty
    @Published private(set) var recentCpuPercents: [Double] = []
    @Published private(set) var cpuMinuteHistory = CpuMinuteHistory()
    @Published private(set) var hasBaseline = false
    @Published private(set) var isStale = false
    @Published private(set) var launchesAtLogin = false
    /// Failures the user should act on: a sample that would not run, a quit
    /// that went wrong.  Shown in red.
    @Published var lastError: String?
    /// A neutral summary of what a quit actually did, which is often not an
    /// error at all ("Quit 1, skipped Safari is a system process.").
    @Published var lastNotice: String?
    /// Only `toggleLoginItem` writes this, so Settings can show it beside the
    /// toggle it actually belongs to.
    @Published private(set) var loginItemError: String?

    // MARK: - Storage / Network lookups

    /// Snapshot of every currently-running bundle id the resolver knows
    /// about.  Used by the Storage pane to mark rows as "running now"
    /// without re-querying NSWorkspace.
    func runningBundleIdsSnapshot() -> Set<String> {
        Set(resolver.runningBundleIds())
    }

    /// Best-effort bundle-id + display-name lookup for the Network pane's
    /// per-pid attribution.  Falls back to a pid-only label when the pid
    /// is not in the resolver table.
    func lookup(pid: pid_t) -> (bundleId: String?, name: String) {
        resolver.lookup(pid)
    }

    /// Returns an icon already captured by the process sampler, without opening a bundle.
    func cachedIcon(bundleIdentifier: String?) -> NSImage? {
        resolver.icon(bundleId: bundleIdentifier, path: nil)
    }

    private var visiblePanelTokens = Set<UUID>()
    private let cloudWidgetConsumer = UUID()

    /// Set by the panel.  History also refreshes while iPhone sharing is on.
    @Published var panelVisible = false {
        didSet {
            guard panelVisible != oldValue else { return }
            restartTimer()
            if panelVisible {
                refreshHistory()
                _ = tick()
            }
        }
    }

    func registerPanelVisible(_ token: UUID) {
        visiblePanelTokens.insert(token)
        panelVisible = true
    }

    func unregisterPanelVisible(_ token: UUID) {
        visiblePanelTokens.remove(token)
        panelVisible = !visiblePanelTokens.isEmpty
    }

    // MARK: - Persisted choices

    @Published var window: TimeWindow = .now { didSet { persist(); scheduleChoiceChanged(); syncViewStateMirror() } }
    @Published var grouping: HogGrouping = .apps {
        didSet { persist(); scheduleChoiceChanged(); syncViewStateMirror(); refreshMenuBarIfReady() }
    }
    @Published var sort: HogSort = .cpu {
        didSet {
            if sort != oldValue {
                sortAscending = false
            }
            persist()
            scheduleChoiceChanged()
            syncViewStateMirror()
        }
    }
    @Published var sortAscending: Bool = false { didSet { persist(); scheduleChoiceChanged(); syncViewStateMirror() } }
    @Published var cpuScale: CpuScale = .perCore { didSet { persist(); syncViewStateMirror(); refreshMenuBarIfReady() } }
    @Published var menuBarLabelMode: MenuBarLabelMode = .historyBars { didSet { persist(); refreshMenuBarIfReady() } }
    @Published var showMenuBarIcon: Bool = false { didSet { persist(); refreshMenuBarIfReady() } }
    @Published var showMenuBarPercent: Bool = true { didSet { persist(); refreshMenuBarIfReady() } }
    /// Picture behind the status item.  Published store changes do not rebuild
    /// it; `refreshMenuBar()` does, and only when the drawing changed.
    let menuBarStatus = MenuBarStatus()
    @Published var refreshInterval: TimeInterval = 5 {
        didSet {
            persist()
            restartTimer()
            writeThroughInfisical(key: InfisicalKey.refreshInterval)
        }
    }
    @Published var backgroundRefreshInterval: TimeInterval = 10 {
        didSet {
            persist()
            restartTimer()
        }
    }
    var effectiveRefreshInterval: TimeInterval {
        panelVisible ? refreshInterval : backgroundRefreshInterval
    }
    @Published var alertsEnabled = false {
        didSet {
            persist()
            alertsSwitched()
            // A row that was in cooldown when alerts were turned off should
            // not fire the moment alerts come back on, and a row that was
            // already most of the way through a sustained window should not
            // finish it without a fresh threshold-crossing tick.  Reset the
            // policy so re-enabling starts from a clean slate.
            if !alertsEnabled { alerts.resetPolicy() }
        }
    }
    /// Per-core, so 300 means three cores fully busy.
    @Published var alertThresholdPercent: Double = 300 {
        didSet {
            persist()
            writeThroughInfisical(key: InfisicalKey.alertThresholdPercent)
        }
    }
    @Published var alertSustainedMinutes: Int = 5 {
        didSet {
            persist()
            writeThroughInfisical(key: InfisicalKey.alertSustainedMinutes)
        }
    }
    @Published var alertWebhookURL: String = "" {
        didSet {
            persist()
            webhookConfiguredMirror.value = !alertWebhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            alerts.webhookURL = alertWebhookURL
            writeThroughInfisical(key: InfisicalKey.alertWebhookURL)
        }
    }
    /// Light when no preference is stored: the current owner ruling
    /// (AGENTS.md Copy, superseding the 2026-09-19 System default) is that
    /// first paint is Light.  A stored Light, Dark or System still wins --
    /// only the no-preference fallback is Light.
    @Published var appearance: AppearanceChoice = .light { didSet { persist() } }
    /// Off until the owner turns it on.  Shares activity telemetry with the paired iPhone.
    @Published var shareWithIPhone = false {
        didSet {
            persist()
            if !loadingSettings { syncCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings.
    @Published var allowRemoteQuit = false {
        didSet {
            persist()
            companionServer.allowRemoteQuit = allowRemoteQuit
            if !loadingSettings { publishCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings, or ticks it when
    /// approving a phone.  Gates the phone's Run Safe Clean button.
    @Published var allowRemoteClean = false {
        didSet {
            persist()
            companionServer.allowRemoteClean = allowRemoteClean
            // Turning the cleaner off takes the held scan with it: turning it
            // back on within the scan's lifetime must not revive a clean.
            if !allowRemoteClean { discardRemoteScan() }
            if !loadingSettings { publishCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings, or ticks it when
    /// approving a phone.  Gates the phone's changes to cleaner exclusions and
    /// to the Mac panel's lookback, grouping and CPU scale.
    @Published var allowRemoteEdit = false {
        didSet {
            persist()
            companionServer.allowRemoteEdit = allowRemoteEdit
            if !loadingSettings { publishCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings.  Deliberately not in
    /// the pairing alert: a Maintain run can retire old git worktrees
    /// and run maintenance on remote servers, so it is granted on purpose.
    /// Gates the phone's Run Now button, and the step detail in the snapshot.
    @Published var allowRemoteMaintain = false {
        didSet {
            persist()
            companionServer.allowRemoteMaintain = allowRemoteMaintain
            if !loadingSettings { publishCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings.  Deliberately not in
    /// the pairing alert: process names, directories and tool reasons name
    /// server internals, so the owner grants it on purpose.  Gates the server
    /// block and the server's Flagged Issues in the snapshot.
    @Published var allowRemoteServerStatus = false {
        didSet {
            persist()
            companionServer.allowRemoteServerStatus = allowRemoteServerStatus
            companionServer.allowRemoteServerControl = serverControlEffective
            if !loadingSettings { publishCompanion() }
        }
    }
    /// Off until the owner turns it on in Mac Settings, and it does nothing
    /// while `allowRemoteServerStatus` is off: a phone that cannot see a row
    /// cannot address it.  Never offered in the pairing alert.
    @Published var allowRemoteServerControl = false {
        didSet {
            persist()
            companionServer.allowRemoteServerControl = serverControlEffective
            if !loadingSettings { publishCompanion() }
        }
    }
    private var serverControlEffective: Bool { allowRemoteServerControl && allowRemoteServerStatus }
    /// What the router was last told, for the tests of the opt-in.
    var serverControlAllowedOnRouter: Bool { companionServer.allowRemoteServerControl }
    /// Whether the router knows a server is set up, for the refresh tests.
    var serverConfiguredOnRouter: Bool { companionServer.serverConfigured }
    @Published private(set) var companionCode = ""
    @Published private(set) var companionStatus = "Off"
    /// Current or recently completed disk clean progress, streamed to the iOS companion.
    @Published private(set) var activeCleanProgress: CompanionCleanProgress? = nil
    /// Unique run token identifying the current active clean operation.
    @Published private(set) var activeCleanRunId: UUID? = nil
    /// True while a phone-requested clean is running, so a second request is
    /// refused instead of starting a second clean.
    private var remoteCleanInFlight = false

    /// The scan the phone's cleaner works from.  The phone sees references into
    /// it, never paths; `RemoteCleanScan` explains why.
    enum RemoteScanState {
        case idle
        case scanning(id: String, tier: CleanTier, category: String)
        case ready(RemoteCleanScan)
    }
    private(set) var remoteScanState: RemoteScanState = .idle
    private var remoteScanTask: Task<Void, Never>?
    private var remoteScanStartedAt: Date?
    private var remoteScanTempPolicy: TempFileSafetyPolicy?
    private var remoteScanTempPolicyRevision: UInt64?
    private var tempPolicyObserver: AnyCancellable?
    /// Tests substitute an isolated local policy, never the owner's defaults.
    var remoteTempPolicy: () -> TempFileSafetyPolicy = { TempFileSafetyPolicy.load() }
    /// Saves the temp file minimum the way Settings > Cleaner does.  Injected
    /// so no test writes the app's real cleaner settings.
    var remoteTempPolicySaver: (Double) -> Void = { _ = TempFileSafetyPolicy.save(hours: $0) }
    /// Registers or unregisters Hog Hunter as a login item.  Injected so no
    /// test touches the real login items.
    var loginItemRegistrar: (Bool) throws -> Void = { enabled in
        if enabled { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
    }
    var loginItemIsEnabled: () -> Bool = { SMAppService.mainApp.status == .enabled }
    /// How long a scan may run before a new one is allowed to replace it.
    var remoteScanWatchdog: TimeInterval = 15 * 60
    /// What a phone-started scan runs.  Tests replace it so no real folder is
    /// walked; the app scans exactly as the Mac's own cleaner does.
    var remoteScanner: (CleanTier, CleanerExclusions, DiskCleaner.ScanDepth, @escaping (String) -> Void) async -> CleanScanReport = { tier, exclusions, depth, progress in
        await DiskCleaner().scan(tier: tier, exclusions: exclusions, depth: depth, progress: progress)
    }
    /// The cleaner a phone-started clean uses.  Tests replace it with one that
    /// touches no files.
    var remoteCleanerFactory: () -> DiskCleaner = { DiskCleaner() }
    /// The exclusions a phone-started scan and clean honor, read fresh each
    /// time.  Tests replace it so the owner's real exclusions do not matter.
    var remoteExclusions: () -> CleanerExclusions = { CleanerExclusions.load() }
    /// Where a clean's row is written, shared with the Mac's own cleaner by
    /// file, not by instance.  Tests pass an in-memory one.
    private let cleanupHistory: CleanupHistoryStore

    /// Sustained-hog notifications.  Settings observes it directly for the
    /// authorization answer.
    let alerts = Alerts()

    /// Free space on the boot volume, for the panel's third card.  Nil until
    /// the first read succeeds and whenever the volume cannot be read, which
    /// the card shows as unavailable rather than as an empty disk.
    @Published private(set) var diskSpace: DiskSpace?

    /// Interface byte counters and their 24-hour peaks, for the Network tab.
    /// Owned here rather than by the tab so the sampling -- and therefore the
    /// peak -- keeps running whether or not anyone is looking.
    let bandwidth: BandwidthStore
    /// The unattended disk-clean regimen.
    ///
    /// It is started with the rest of the store so its cadence holds whether
    /// or not anyone has the panel open.  It does nothing while
    /// `CleanRegimen.isEnabled` is false, which is the default: an
    /// unattended delete is something the owner turns on, not something an
    /// upgrade grants.
    private let cleanRegimen = CleanRegimenRunner.shared
    /// True while this store holds the shared runner.  The runner is
    /// process-wide, so a store releases it only if it asked for it, and the
    /// runner stops when the last holder lets go.
    private var holdsCleanRegimen = false
    /// Writes the read-only status file Muster reads (see `HostStatusReport.swift`).
    private let hostStatus = HostStatusReporter()
    /// Reports written since the last drive probe made for them.
    var hostStatusReportsSinceProbe = 0

    /// The one Maintain store.  The Mac's Storage tab and the iPhone
    /// route both use it, so a run started from either is the only run.
    let maintain: MaintainStore
    /// The one control for server process and workload actions, shared by the
    /// Mac's own menus and the phone's server routes, so a Mac action and a
    /// phone action cannot run at once.  Either side's `isWorking` refuses
    /// the other's next action until the run lands.
    let serverControl: ServerControl
    /// The one control for server maintenance, shared the same way.  The
    /// process and workload menus stay disabled while it works, and the
    /// maintenance card stays disabled while `serverControl` works.
    let serverMaintenance: ServerMaintenanceControl
    /// What the phone's server control routes run, on the two shared
    /// controls above — the same instances the Mac's UI uses.
    let serverActions: CompanionServerActions
    /// The one Activity Focus session for this run of the app, over the
    /// live backend.  Creating it only reads the journal; nothing is
    /// changed until the owner prioritizes something.
    let focus: ActivityFocusSession
    /// Set at launch only, when the Focus journal could not be read:
    /// the one Focus fact the session itself has no outcome to carry.
    @Published private(set) var focusLaunchNote: String?
    private var maintainObservers = Set<AnyCancellable>()
    private var serverStatusMemo = CompanionServerStatusMemo()

    /// UserDefaults keys, shared with any `@AppStorage` view that edits them.
    enum Key {
        static let window = "window"
        static let grouping = "grouping"
        static let sort = "sort"
        static let sortAscending = "sortAscending"
        static let cpuScale = "cpuScale"
        static let menuBarLabelMode = "menuBarLabelMode"
        static let showMenuBarIcon = "showMenuBarIcon"
        static let showMenuBarPercent = "showMenuBarPercent"
        static let infisicalProjectId = "infisicalProjectId"
        static let refreshInterval = "refreshInterval"
        static let backgroundRefreshInterval = "backgroundRefreshInterval"
        static let alertsEnabled = "alertsEnabled"
        static let alertThresholdPercent = "alertThresholdPercent"
        static let alertSustainedMinutes = "alertSustainedMinutes"
        static let alertWebhookURL = "alertWebhookURL"
        static let appearance = "appearance"
        static let shareWithIPhone = "shareWithIPhone"
        static let allowRemoteQuit = "allowRemoteQuit"
        static let allowRemoteClean = "allowRemoteClean"
        static let allowRemoteEdit = "allowRemoteEdit"
        static let allowRemoteMaintain = "allowRemoteMaintain"
        static let allowRemoteServerStatus = "allowRemoteServerStatus"
        static let allowRemoteServerControl = "allowRemoteServerControl"
        static let companionCode = "companionCode"
        static let companionPeerID = "companionPeerID"
        static let settingsTab = "settingsTab"
        static let focusTameStrength = "focusTameStrength"
        static let focusPrioritizeStrength = "focusPrioritizeStrength"
        /// Minutes a Prioritize session may run; 0 is No Limit.
        static let focusDurationMinutes = "focusDurationMinutes"
        static let focusRemindersEnabled = "focusRemindersEnabled"
        static let focusReminderIntervalMinutes = "focusReminderIntervalMinutes"

        /// Settings keys renamed with the Vacuum -> Maintain rename, mapped
        /// old -> new.  The stored opt-in and the persisted tab selection both
        /// carried "vacuum", so a build written before the rename would
        /// otherwise read as "never granted" and silently re-lock the phone.
        static let renamedKeys: [String: String] = [
            "allowRemoteVacuum": "allowRemoteMaintain",
        ]

        /// Settings keys that no longer have a setting behind them.  The menu
        /// bar window is the only quick view now, so the attach/detach
        /// preference is gone; the stored value is cleared rather than left
        /// behind for a build that will never read it.
        static let retiredKeys: [String] = [
            "dockedToMenuBar",
        ]
    }

    /// Carries a stored value across a key rename instead of resetting it.
    ///
    /// Only runs when the new key is absent: once the app has written the new
    /// key the old one is gone, so re-running is a no-op and cannot undo a
    /// later change.  Runs after the initial load, so every property is
    /// already populated when the moved value is assigned back.
    private func migrateRenamedKeys() {
        for (oldKey, newKey) in Key.renamedKeys where defaults.object(forKey: newKey) == nil {
            guard let value = defaults.object(forKey: oldKey) else { continue }
            defaults.set(value, forKey: newKey)
            defaults.removeObject(forKey: oldKey)
            if newKey == Key.allowRemoteMaintain {
                allowRemoteMaintain = value as? Bool ?? false
            }
        }
    }

    /// Drops the stored values of settings that no longer exist, so a saved
    /// preference is not left behind for a build that will never read it.
    private func clearRetiredKeys() {
        for key in Key.retiredKeys {
            defaults.removeObject(forKey: key)
        }
    }

    private let companionServer: CompanionServer
    /// Whether a webhook is set, readable from the server queue.  The URL
    /// itself is main-actor state and a secret; the router only needs to know
    /// whether a test message has anywhere to go.
    private let webhookConfiguredMirror = CompanionLocked(false)
    /// When a phone last asked for a test message.  A test posts to the owner's
    /// Slack or Discord, so they are spaced out.
    private let lastWebhookTestAt = CompanionLocked(Date.distantPast)
    /// A sample pauses its target and writes a report that can be megabytes,
    /// so one runs at a time, whoever asked.
    private let sampleInFlight = CompanionLocked(false)
    /// The Mac's view state, mirrored for the server queue.  The published
    /// properties are main-actor state and the phone's view route answers on
    /// the server queue, so the reply cannot read them there.
    private let viewStateMirror = CompanionLocked(CompanionViewState())
    nonisolated static let webhookTestCooldown: TimeInterval = 15
    /// The phones paired with this Mac, one token each.
    let companionDevices: CompanionDeviceRegistry
    /// Paired phones, newest first, for Settings.  Refreshed when one pairs or
    /// is revoked and whenever Settings opens.
    @Published private(set) var pairedDevices: [CompanionDevice] = []
    private var companionPeerID = ""

    // MARK: - Machinery

    private let queue = DispatchQueue(label: "hoghunter.sampling", qos: .utility)
    private let sampler = Sampler()
    private let history: HistoryStore
    private let resolver = MetadataResolver()
    private let defaults: UserDefaults
    private let infisical: InfisicalSettings
    private var appliedInfisicalProjectId: String?
    private var migratedSettingsReady = false

    /// App-lived cursors survive panel recreation; one idle task shares the view's executor.
    lazy var directoryUsage = DirectoryUsageStore()
    private var directoryIdleTask: Task<Void, Never>?
    private var timer: Timer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var isSampling = false
    private var started = false
    private var tickIndex = 0
    private var loadingSettings = false
    /// True while Infisical values are being applied over the local settings,
    /// so the apply does not write the same values back to Infisical.
    private var applyingInfisical = false
    private var lastTickAt = Date.distantPast
    private var menuBarAppearanceObserver: NSKeyValueObservation?

    private var samples: [ProcessKey: ProcessSample] = [:]
    private struct ActivitySelection: Equatable {
        var window: TimeWindow
        var grouping: HogGrouping
        var sort: HogSort
        var ascending: Bool
    }

    private struct RankedActivity {
        var selection: ActivitySelection
        var rows: [HogRow]
        // Both companion shortlists use the same sample, window and grouping.
        var cpuRows: [HogRow]
        var memoryRows: [HogRow]
    }

    private struct HistoryActivity {
        var rankings: RankedActivity
        var coverage: HistoryStore.Coverage
        var error: String?
    }

    @Published private var liveActivity: RankedActivity?
    @Published private var historyActivity: HistoryActivity?

    private var activitySelection: ActivitySelection {
        ActivitySelection(window: window, grouping: grouping, sort: sort, ascending: sortAscending)
    }

    private var selectedHistory: HistoryActivity? {
        guard historyActivity?.rankings.selection == activitySelection else { return nil }
        return historyActivity
    }

    private var selectedActivity: RankedActivity? {
        if window != .now { return selectedHistory?.rankings }
        guard liveActivity?.selection == activitySelection else { return nil }
        return liveActivity
    }

    var rows: [HogRow] { selectedActivity?.rows ?? [] }
    var historyError: String? { selectedHistory?.error }
    var isReadingHistory: Bool { window != .now && selectedHistory == nil }

    /// The full, untruncated snapshot from the last tick -- not display-sorted
    /// or cut to 25 -- so `currentTopHog` can find the true busiest row even
    /// when it would not have made the panel's own list.
    private(set) var lastProcesses: [ProcessSample] = []
    private var lastGroups: [Grouping.Group] = []

    /// History is written every fifth tick, so one history tick covers five
    /// refresh intervals.
    private static let recordEvery = 5
    /// Free space is a stat call, not a sample: once a minute is far more often
    /// than a human watches a disk fill up.
    private static let diskRefreshEvery = 20
    static let rowLimit = 25
    /// How many runaway-CPU candidates Flagged Issues considers per sample.
    private static let runawayHogLimit = 3

    /// Default arguments are nonisolated.  `InfisicalSettings.shared` is
    /// main-actor isolated, so resolve it in this body.
    init(
        historyURL: URL? = nil,
        defaults: UserDefaults = .standard,
        infisical: InfisicalSettings? = nil,
        cleanupHistory: CleanupHistoryStore = CleanupHistoryStore(inMemory: false),
        maintain: MaintainStore? = nil,
        startImmediately: Bool = true,
        serverControl: ServerControl? = nil,
        serverMaintenance: ServerMaintenanceControl? = nil,
        serverAudit: CompanionServerActions.Audit? = nil
    ) {
        let infisical = infisical ?? InfisicalSettings.shared
        self.defaults = defaults
        self.cleanupHistory = cleanupHistory
        let devices = CompanionDeviceRegistry(defaults: defaults)
        self.companionDevices = devices
        self.companionServer = CompanionServer(devices: devices)
        self.pairedDevices = devices.devices
        self.infisical = infisical
        let history = HistoryStore(url: historyURL ?? HistoryStore.defaultURL)
        self.history = history
        self.bandwidth = BandwidthStore(history: history)
        let maintainStore = maintain ?? MaintainStore()
        self.maintain = maintainStore
        let sharedControl = serverControl ?? ServerControl()
        self.serverControl = sharedControl
        let sharedMaintenance = serverMaintenance ?? ServerMaintenanceControl()
        self.serverMaintenance = sharedMaintenance
        self.serverActions = CompanionServerActions(
            vps: maintainStore.vpsStore,
            control: sharedControl,
            maintenance: sharedMaintenance,
            isMaintainRunning: { [weak maintainStore] in maintainStore?.isRunningNow ?? false },
            audit: serverAudit ?? CompanionServerActions.defaultAudit
        )
        self.focus = ActivityFocusSession(
            controller: ActivityFocusLiveBackend.controller(),
            clock: ActivityFocusLiveBackend.systemClock()
        )
        loadSettings()
        if startImmediately {
            recoverFocusJournal()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(applicationWillTerminate),
                name: NSApplication.willTerminateNotification,
                object: nil
            )
        }
        setupCompanionHandlers()
        observeMaintain()
        tempPolicyObserver = NotificationCenter.default.publisher(for: .tempFileSafetyPolicyChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.invalidateRemoteScanIfTempPolicyChanged() }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(defaultsChanged),
            name: UserDefaults.didChangeNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(infisicalDidRefresh),
            name: .infisicalSettingsDidRefresh,
            object: infisical
        )
        applyInfisicalOverrides()
        observeMenuBarAppearance()
        if startImmediately && ApplicationRunMode.current.allowsLiveProbes { start() }
    }

    deinit {
        menuBarAppearanceObserver?.invalidate()
        directoryIdleTask?.cancel()
        timer?.invalidate()
        pressureSource?.cancel()
        companionServer.stop()
        if holdsCleanRegimen { cleanRegimen.release() }
    }

    // MARK: - Lifecycle

    func start() {
        guard !started, ApplicationRunMode.current.allowsLiveProbes else { return }
        started = true
        CloudResourceStore.shared.start(cloudWidgetConsumer)
        directoryUsage.setMeasurementEnabled(true)
        directoryIdleTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                var delay: TimeInterval = 15
                if let self {
                    if !self.panelVisible {
                        await self.directoryUsage.refreshWhenIdle()
                        delay = max(15, self.directoryUsage.nextRefreshDelay)
                    }
                } else { return }
                try? await Task.sleep(for: .seconds(delay))
            }
        }
        refreshLoginItem()
        // Opening, migrating and first-pruning the database is up to half a
        // second of work on an upgrade, so it happens on the sampling queue.
        // The queue is serial, so this lands before the first tick's snapshot.
        let history = self.history
        queue.async { history.openIfNeeded() }
        bandwidth.start()
        // The unattended clean regimen keeps its cadence here, beside the
        // bandwidth monitor, so it does not depend on the panel being open.
        // `requireUserPresent` asks the store whether the panel is open.
        cleanRegimen.presenceProvider = { [weak self] in self?.panelVisible ?? false }
        cleanRegimen.acquire()
        holdsCleanRegimen = true
        hostStatus.start { [weak self] in await self?.hostStatusSource() }
        // Settle the notification decision now rather than at the moment the
        // first alert fires, which would post before the prompt was answered.
        if alertsEnabled { alerts.requestAuthorization() }
        tick()
        restartTimer()
        watchMemoryPressure()
        syncCompanion()
    }

    func stop() {
        if started { CloudResourceStore.shared.stop(cloudWidgetConsumer) }
        directoryIdleTask?.cancel()
        directoryIdleTask = nil
        directoryUsage.setMeasurementEnabled(false)
        hostStatus.stop()
        timer?.invalidate()
        timer = nil
        pressureSource?.cancel()
        pressureSource = nil
        if holdsCleanRegimen {
            holdsCleanRegimen = false
            cleanRegimen.release()
        }
        started = false
    }

    private func restartTimer() {
        guard started else { return }
        timer?.invalidate()
        let timer = Timer(timeInterval: effectiveRefreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshStaleness()
                self?.tick()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Pressure transitions ask for a fresh reading, but a full pass over the
    /// process table is the most expensive thing Hog Hunter does and pressure
    /// flapping is exactly when the machine can least afford it.  A pressure
    /// tick replaces the next scheduled one rather than adding to it, so the
    /// rate is capped at one pass per refresh interval however hard it flaps.
    private func watchMemoryPressure() {
        pressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                guard Date().timeIntervalSince(self.lastTickAt) >= self.effectiveRefreshInterval else { return }
                // `tick()` no-ops when a sample is already in flight, in which
                // case the timer that would otherwise fire on schedule must be
                // left alone -- restarting it here would delay that pending
                // tick for no reason.
                if self.tick() {
                    self.restartTimer()
                }
            }
        }
        source.resume()
        pressureSource = source
    }

    // MARK: - Sampling

    /// Starts a sample, or returns `false` without doing anything when one is
    /// already in flight.
    @discardableResult
    func tick() -> Bool {
        guard ApplicationRunMode.current.allowsLiveProbes, !isSampling else { return false }
        lastTickAt = Date()
        isSampling = true
        let sampler = self.sampler
        queue.async {
            let snapshot = sampler.snapshot()
            DispatchQueue.main.async { [weak self] in
                self?.apply(snapshot)
            }
        }
        return true
    }

    private func apply(_ snapshot: Snapshot) {
        isSampling = false
        tickIndex += 1
        pulse = snapshot.pulse
        hasBaseline = snapshot.hasBaseline
        isStale = false

        if snapshot.hasBaseline {
            cpuMinuteHistory.record(percent: snapshot.pulse.cpuPercent, at: snapshot.pulse.sampledAt)
        }

        recentCpuPercents.append(snapshot.pulse.cpuPercent)
        if recentCpuPercents.count > 30 {
            recentCpuPercents.removeFirst()
        }

        samples = Dictionary(uniqueKeysWithValues: snapshot.processes.map { ($0.key, $0) })
        // A Focus target that has exited ends its session on this tick,
        // so what was lowered for it is put back promptly rather than
        // whenever somebody happens to notice.
        focus.checkTarget()
        // The running-app table is the most expensive thing Hog Hunter does on
        // the main actor (NSWorkspace.shared.runningApplications enumerates
        // ~250 apps and reading four properties off each costs ~40 ms), so it
        // is rebuilt on a slower cadence than the sampler: every fifth tick,
        // which matches the history-record cadence (default ~15 s with a 3 s
        // refresh).  Every twentieth tick is a force refresh, which re-reads
        // an app even when it has already settled, so an app promoted from
        // accessory to regular (or back) after launch picks up the change.
        let resolverTick = tickIndex % 5 == 0
        let forceRefresh = tickIndex % 20 == 0
        if resolverTick {
            resolver.refreshRunningApps(force: forceRefresh)
        }
        let groups = Grouping.groups(
            snapshot.processes,
            isRegularApp: { [resolver] pid in resolver.isRegularApp(pid) },
            bundleId: { [resolver] pid in resolver.bundleId(pid) }
        )

        lastProcesses = snapshot.processes
        lastGroups = groups
        if window == .now {
            rebuildLiveActivity()
        } else if liveActivity != nil {
            liveActivity = nil
        }

        if alertsEnabled {
            alerts.evaluate(
                candidates: alertCandidates(snapshot.processes, groups: groups),
                threshold: alertThresholdPercent,
                sustained: TimeInterval(alertSustainedMinutes) * 60,
                now: snapshot.pulse.sampledAt
            )
        }

        if tickIndex % Self.recordEvery == 0 {
            var groupKeyByProcess: [ProcessKey: String] = [:]
            for group in groups {
                for member in group.members { groupKeyByProcess[member.key] = group.key }
            }
            record(snapshot.processes, groupKeys: groupKeyByProcess, coreCount: snapshot.pulse.coreCount)
        }
        if ApplicationRunMode.current.allowsLiveProbes && (tickIndex % Self.diskRefreshEvery == 0 || diskSpace == nil) {
            refreshDiskSpace()
        }
        if tickIndex % 60 == 0 {
            resolver.prune(live: Set(samples.keys))
        }
        if window != .now { refreshHistory() }
        publishHostWidgets()
        publishCompanion()
        refreshMenuBar()
    }

    /// Whether a disk-space measurement is already running on the sampling
    /// queue, so a slow one is never stacked behind itself.
    private var diskSpaceRefreshInFlight = false

    /// `DiskSpace.current()` reads `volumeAvailableCapacityForImportantUsage`,
    /// which makes CacheDelete account for the volume's purgeable space on
    /// the calling thread.  On a nearly full disk that accounting took
    /// seconds, and because it ran inside `apply` it hung the main thread
    /// (HOGHUNTER-5: the hang stack bottoms out in `-[CacheDeleteVolume
    /// used]`).  Measure on the sampling queue and publish the result back
    /// instead; the cadence and the nil-means-unmeasured contract are
    /// unchanged.
    private func refreshDiskSpace() {
        guard !diskSpaceRefreshInFlight else { return }
        diskSpaceRefreshInFlight = true
        queue.async { [weak self] in
            let space = DiskSpace.current()
            DispatchQueue.main.async { [weak self] in
                self?.applyDiskSpace(space)
            }
        }
    }

    private func applyDiskSpace(_ space: DiskSpace?) {
        diskSpaceRefreshInFlight = false
        diskSpace = space
    }

    private func record(_ processes: [ProcessSample], groupKeys: [ProcessKey: String], coreCount: Int) {
        var bundles: [ProcessKey: String] = [:]
        for process in processes {
            if let bundle = resolver.bundleId(process.key.pid) { bundles[process.key] = bundle }
        }
        let history = self.history
        queue.async {
            history.record(
                samples: processes,
                groupKey: { groupKeys[$0.key] ?? "proc:\($0.key.pid)-\($0.key.startTime)" },
                bundleId: { bundles[$0.key] },
                coreCount: coreCount
            )
            history.prune()
        }
    }

    // MARK: - Row identity

    /// Row ids are shared with `AlertPolicy`, so both live in one place.  The
    /// two grouping modes keep separate namespaces on purpose: an app's summed
    /// CPU and one member process's CPU are different measurements and must not
    /// share a sustained clock.
    private static func processRowId(_ key: ProcessKey) -> String {
        "p-\(key.pid)-\(key.startTime)"
    }

    private static func groupRowId(_ key: String) -> String {
        "a-\(key)"
    }

    /// The member whose metadata stands for the whole group: its owner when
    /// there is one, otherwise its largest process.  Static and `nonisolated`:
    /// it only reads the group handed to it, never store state, and is called
    /// from the `nonisolated` `alertCandidates(processes:groups:...)` below.
    private nonisolated static func anchorKey(_ group: Grouping.Group) -> ProcessKey {
        if let owner = group.ownerPid,
           let sample = group.members.first(where: { $0.key.pid == owner }) {
            return sample.key
        }
        return group.members.max(by: { $0.footprintBytes < $1.footprintBytes })?.key ?? group.members[0].key
    }

    // MARK: - Alerts

    /// One hog worth alerting on, selected but not yet named: `candidate.name`
    /// is a fallback (the raw process or group name) and `resolveKey` is the
    /// key the caller should resolve display metadata for, if it wants a
    /// nicer name than the fallback.
    struct AlertCandidateSelection {
        var candidate: Alerts.Candidate
        var resolveKey: ProcessKey
    }

    /// Everything at or above the alert threshold, whatever the panel is
    /// showing.  Alerting must not depend on the display list: with Sort set to
    /// Memory, a process burning six cores can sit far outside the 25 largest
    /// memory consumers and would never be considered at all.  Filtering by the
    /// threshold first keeps this cheap -- the set is bounded by total CPU
    /// divided by the threshold, so it is normally empty.
    ///
    /// Pure: no store state and no metadata resolution, so it is exercised
    /// directly by `AlertCandidatesTests` without a `HogStore` in sight, and
    /// `nonisolated` so those tests can call it without hopping to the main
    /// actor.  The instance-level `alertCandidates(_:groups:)` below is a
    /// thin wrapper that resolves display names afterwards.
    nonisolated static func alertCandidates(
        processes: [ProcessSample],
        groups: [Grouping.Group],
        grouping: HogGrouping,
        threshold: Double,
        processRowId: (ProcessKey) -> String,
        groupRowId: (String) -> String
    ) -> [AlertCandidateSelection] {
        if grouping == .processes {
            return processes
                .filter { $0.cpuPercent >= threshold }
                .map { process in
                    AlertCandidateSelection(
                        candidate: Alerts.Candidate(
                            id: processRowId(process.key),
                            name: process.name,
                            cpuPercent: process.cpuPercent
                        ),
                        resolveKey: process.key
                    )
                }
        }
        return groups
            .filter { $0.cpuPercent >= threshold }
            .map { group in
                let anchor = anchorKey(group)
                return AlertCandidateSelection(
                    candidate: Alerts.Candidate(
                        id: groupRowId(group.key),
                        name: group.name,
                        cpuPercent: group.cpuPercent
                    ),
                    resolveKey: anchor
                )
            }
    }

    /// Resolves the pure selection above into candidates with real display
    /// names, touching the resolver only for the keys actually selected.
    private func alertCandidates(
        _ processes: [ProcessSample],
        groups: [Grouping.Group]
    ) -> [Alerts.Candidate] {
        let selections = Self.alertCandidates(
            processes: processes,
            groups: groups,
            grouping: grouping,
            threshold: alertThresholdPercent,
            processRowId: { Self.processRowId($0) },
            groupRowId: { Self.groupRowId($0) }
        )
        guard !selections.isEmpty else { return [] }
        let metadata = resolver.resolve(selections.map(\.resolveKey), samples: samples)
        return selections.map { selection in
            var candidate = selection.candidate
            if let name = metadata[selection.resolveKey]?.displayName {
                candidate.name = name
            }
            return candidate
        }
    }

    // MARK: - Live rows

    private func rebuildLiveActivity() {
        liveActivity = RankedActivity(
            selection: ActivitySelection(window: .now, grouping: grouping, sort: sort, ascending: sortAscending),
            rows: buildLiveRows(lastProcesses, groups: lastGroups, order: sort, ascending: sortAscending),
            cpuRows: buildLiveRows(lastProcesses, groups: lastGroups, order: .cpu, ascending: false, authoritative: true),
            memoryRows: buildLiveRows(lastProcesses, groups: lastGroups, order: .memory, ascending: false, authoritative: true)
        )
    }

    /// The top rows under one explicit order, descending unless asked.
    /// The authoritative shortlists call this with `.cpu` and `.memory`
    /// descending, so both come from the same sample and grouping as the
    /// displayed rows while the Mac's own sort stays untouched.
    /// A CPU-ranked build ignores that order, keeps only the heaviest few,
    /// and answers "who is burning the most CPU in this sample".
    private func buildLiveRows(_ processes: [ProcessSample], groups: [Grouping.Group], order: HogSort, ascending: Bool, cpuRanked: Bool = false, authoritative: Bool = false) -> [HogRow] {
        if grouping == .processes {
            // Sorted before truncation, so the top 25 really are the top 25.
            // An authoritative build orders by the raw metric, so the
            // bucketed near-tie ordering used for display can never push
            // the true leader out of a shortlist at the cutoff (Kody, HH#437).
            let ordered = cpuRanked
                ? processes.sorted { $0.cpuPercent > $1.cpuPercent }
                : authoritative
                    ? processes.sorted { processOrderRaw($0, $1, order: order) }
                    : processes.sorted { processOrderDescending($0, $1, order: order) }
            let top = ordered.prefix(cpuRanked ? Self.runawayHogLimit : Self.rowLimit)
            let ranked = !cpuRanked && ascending ? Array(top.reversed()) : Array(top)
            let metadata = resolver.resolve(ranked.map(\.key), samples: samples)
            return ranked.map { process in
                let reason = ProcessControl.blockReason(for: process)
                return HogRow(
                    id: Self.processRowId(process.key),
                    keys: [process.key],
                    name: metadata[process.key]?.displayName ?? process.name,
                    detail: "pid \(process.key.pid) · \(process.threadCount) threads",
                    cpuPercent: process.cpuPercent,
                    memoryBytes: process.footprintBytes,
                    peakMemoryBytes: nil,
                    presence: nil,
                    icon: metadata[process.key]?.icon,
                    path: process.path.isEmpty ? nil : process.path,
                    isApp: metadata[process.key]?.activationPolicy == .regular,
                    isGroup: false,
                    canQuit: reason == nil,
                    quitBlockReason: reason,
                    isTamed: process.isTamed,
                    isSleepBlocker: process.isSleepBlocker,
                    canTame: reason == nil
                )
            }
        }

        let orderedGroups = cpuRanked
            ? groups.sorted { $0.cpuPercent > $1.cpuPercent }
            : authoritative
                ? groups.sorted { groupOrderRaw($0, $1, order: order) }
                : groups.sorted { groupOrderDescending($0, $1, order: order) }
        let top = orderedGroups.prefix(cpuRanked ? Self.runawayHogLimit : Self.rowLimit)
        let ranked = !cpuRanked && ascending ? Array(top.reversed()) : Array(top)
        let anchors = ranked.map(Self.anchorKey)
        let metadata = resolver.resolve(anchors, samples: samples)

        return zip(ranked, anchors).map { group, anchor in
            let blocks = group.members.map { ProcessControl.blockReason(for: $0) }
            let canQuit = blocks.contains(where: { $0 == nil })
            let isTamed = Self.groupIsTamed(group.members)
            let isSleepBlocker = group.members.contains(where: \.isSleepBlocker)
            return HogRow(
                id: Self.groupRowId(group.key),
                keys: group.members.map(\.key),
                name: metadata[anchor]?.displayName ?? group.name,
                detail: groupDetail(group),
                cpuPercent: group.cpuPercent,
                memoryBytes: group.memoryBytes,
                peakMemoryBytes: nil,
                presence: nil,
                icon: metadata[anchor]?.icon,
                path: group.path,
                isApp: group.isApp,
                isGroup: group.members.count > 1,
                canQuit: canQuit,
                quitBlockReason: canQuit ? nil : blocks.compactMap { $0 }.first,
                isTamed: isTamed,
                isSleepBlocker: isSleepBlocker,
                canTame: canQuit
            )
        }
    }

    /// Tame skips protected members (another user's, a system process), so
    /// they can never read as tamed.  A row reads as tamed when every member
    /// Tame can reach is, or an app with one protected helper never shows
    /// TAMED.
    nonisolated static func groupIsTamed(_ members: [ProcessSample]) -> Bool {
        let tameable = members.filter { ProcessControl.blockReason(for: $0) == nil }
        return !tameable.isEmpty && tameable.allSatisfy(\.isTamed)
    }

    private func groupDetail(_ group: Grouping.Group) -> String {
        let count = group.members.count
        let suffix = count > 1 ? " · \(count) processes" : ""
        if let bundle = group.bundleId, !bundle.isEmpty { return bundle + suffix }
        if let owner = group.ownerPid { return "pid \(owner)" + suffix }
        return "pid \(group.members[0].key.pid)" + suffix
    }

    private func processOrderDescending(_ a: ProcessSample, _ b: ProcessSample, order: HogSort) -> Bool {
        if let order = resourceOrder(a.cpuPercent, a.footprintBytes, b.cpuPercent, b.footprintBytes, order: order) {
            return order
        }
        let nameOrder = a.name.localizedStandardCompare(b.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        if a.key.pid != b.key.pid { return a.key.pid < b.key.pid }
        return a.key.startTime < b.key.startTime
    }

    /// Raw-metric order for the authoritative shortlists: the true
    /// leader always ranks first, because no bucketing rounds its
    /// reading into a tie that the other metric then breaks.  The
    /// stable tail matches the display order's, so equal rows keep a
    /// deterministic order.
    private func processOrderRaw(_ a: ProcessSample, _ b: ProcessSample, order: HogSort) -> Bool {
        let aCpu = a.cpuPercent.isFinite ? a.cpuPercent : 0
        let bCpu = b.cpuPercent.isFinite ? b.cpuPercent : 0
        if order == .memory {
            if a.footprintBytes != b.footprintBytes { return a.footprintBytes > b.footprintBytes }
            if aCpu != bCpu { return aCpu > bCpu }
        } else {
            if aCpu != bCpu { return aCpu > bCpu }
            if a.footprintBytes != b.footprintBytes { return a.footprintBytes > b.footprintBytes }
        }
        let nameOrder = a.name.localizedStandardCompare(b.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        if a.key.pid != b.key.pid { return a.key.pid < b.key.pid }
        return a.key.startTime < b.key.startTime
    }

    private func groupOrderRaw(_ a: Grouping.Group, _ b: Grouping.Group, order: HogSort) -> Bool {
        let aCpu = a.cpuPercent.isFinite ? a.cpuPercent : 0
        let bCpu = b.cpuPercent.isFinite ? b.cpuPercent : 0
        if order == .memory {
            if a.memoryBytes != b.memoryBytes { return a.memoryBytes > b.memoryBytes }
            if aCpu != bCpu { return aCpu > bCpu }
        } else {
            if aCpu != bCpu { return aCpu > bCpu }
            if a.memoryBytes != b.memoryBytes { return a.memoryBytes > b.memoryBytes }
        }
        let nameOrder = a.name.localizedStandardCompare(b.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return a.key < b.key
    }

    private func groupOrderDescending(_ a: Grouping.Group, _ b: Grouping.Group, order: HogSort) -> Bool {
        if let order = resourceOrder(a.cpuPercent, a.memoryBytes, b.cpuPercent, b.memoryBytes, order: order) {
            return order
        }
        let nameOrder = a.name.localizedStandardCompare(b.name)
        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
        return a.key < b.key
    }

    private func resourceOrder(_ aCpu: Double, _ aBytes: UInt64, _ bCpu: Double, _ bBytes: UInt64, order: HogSort) -> Bool? {
        // Fixed buckets keep near ties transitive across the entire list.
        if order == .memory {
            let aMemory = HogFormat.memoryBucket(aBytes)
            let bMemory = HogFormat.memoryBucket(bBytes)
            if aMemory != bMemory { return aMemory > bMemory }
        }
        let aCpuBucket = ((aCpu.isFinite ? aCpu : 0) * 10).rounded(.toNearestOrEven)
        let bCpuBucket = ((bCpu.isFinite ? bCpu : 0) * 10).rounded(.toNearestOrEven)
        if aCpuBucket != bCpuBucket { return aCpuBucket > bCpuBucket }
        if aBytes != bBytes { return aBytes > bBytes }
        return nil
    }

    // MARK: - History rows

    /// A `@Published` `didSet` runs while SwiftUI is applying the picker's own
    /// binding, and reassigning `rows` there draws "Publishing changes from
    /// within view updates is not allowed".  The rebuild is hopped to the next
    /// main-actor turn, which is the same run loop pass as far as the user is
    /// concerned: the picker still refreshes immediately.
    private func scheduleChoiceChanged() {
        Task { @MainActor [weak self] in
            self?.choiceChanged()
        }
    }

    private func choiceChanged() {
        if window == .now {
            rebuildLiveActivity()
        } else {
            refreshHistory()
        }
        publishCompanion()
    }

    private func refreshHistory() {
        let selection = activitySelection
        guard let lookback = selection.window.lookback, panelVisible || shareWithIPhone else { return }
        let history = self.history
        let groupByApp = selection.grouping == .apps
        let limit = Self.rowLimit
        let secondsPerTick = refreshInterval * Double(Self.recordEvery)
        queue.async {
            let aggregates = history.aggregates(
                lookback: lookback, groupByApp: groupByApp, sort: selection.sort, ascending: selection.ascending, limit: limit
            )
            let activityError = history.lastError
            // The phone ranks independently from the Mac's displayed sort.
            let cpuAggregates = history.aggregates(lookback: lookback, groupByApp: groupByApp, sort: .cpu, limit: limit)
            let cpuError = history.lastError
            let memoryAggregates = history.aggregates(lookback: lookback, groupByApp: groupByApp, sort: .memory, limit: limit)
            let memoryError = history.lastError
            let coverage = history.coverage(lookback: lookback, secondsPerTick: secondsPerTick)
            let error = activityError ?? cpuError ?? memoryError ?? history.lastError
            DispatchQueue.main.async { [weak self] in
                guard let self, selection == self.activitySelection else { return }
                // History rows have no live process keys and remain read-only.
                self.historyActivity = HistoryActivity(
                    rankings: RankedActivity(
                        selection: selection,
                        rows: aggregates.map { self.historyRow($0) },
                        cpuRows: cpuAggregates.map { self.historyRow($0) },
                        memoryRows: memoryAggregates.map { self.historyRow($0) }
                    ),
                    coverage: coverage,
                    error: error
                )
                self.publishCompanion()
            }
        }
    }

    /// One history row.  Shared by the displayed rows and both authoritative
    /// shortlists, so a row means the same thing in every list.
    private func historyRow(_ item: HistoryStore.Aggregate) -> HogRow {
        HogRow(
            id: "h-\(item.key)",
            keys: [],
            name: resolver.displayName(bundleId: item.bundleId, fallback: item.name),
            detail: historyDetail(item),
            cpuPercent: item.avgCpu,
            memoryBytes: UInt64(max(0, item.avgMemoryBytes)),
            peakMemoryBytes: item.peakMemoryBytes,
            presence: item.presence,
            icon: resolver.icon(bundleId: item.bundleId, path: nil),
            path: nil,
            isApp: item.bundleId != nil,
            isGroup: false,
            canQuit: false,
            quitBlockReason: "only in history",
            isTamed: false,
            isSleepBlocker: false,
            canTame: false
        )
    }

    private func historyDetail(_ item: HistoryStore.Aggregate) -> String {
        "avg CPU · peak \(HogFormat.memory(item.peakMemoryBytes)) · seen \(HogFormat.percent(item.presence))"
    }

    // MARK: - Captions

    var cpuCaption: String {
        "\(HogFormat.percent(pulse.cpuPercent / 100)) of all \(pulse.coreCount) cores"
    }

    /// The heaviest CPU users in the last FULL live sample, ranked by CPU.
    ///
    /// Built from `lastProcesses` / `lastGroups`, never from `rows`: `rows`
    /// is the panel's display list — the top 25 by the user's chosen Sort,
    /// or history aggregates while a time window is selected — so a process
    /// burning several cores while holding little memory can sit outside it
    /// entirely, and a history window's rows are not live at all.  Flagged
    /// Issues evaluate runaway CPU from this list instead (HH-256), the same
    /// full-sample rule the menu bar's top hog and the alert candidates
    /// already follow.
    var runawayCPUHogRows: [HogRow] {
        buildLiveRows(lastProcesses, groups: lastGroups, order: sort, ascending: sortAscending, cpuRanked: true)
    }

    /// Current prioritized health and resource issues across Mac and configured remote server.
    var flaggedIssues: [FlaggedIssue] {
        let vps = maintain.vpsStore
        return FlaggedIssueEvaluator.evaluate(
            macStore: self,
            vpsSnapshot: vps.snapshot,
            vpsError: vps.lastReadError,
            vpsConfigured: !vps.configuredHost.isEmpty,
            vpsStale: vps.isStale,
            externalDrives: MountedDriveStore.shared.rows
        )
    }

    /// Just the two numbers: "13.3 of 16 GB".
    var memorySizeCaption: String {
        "\(gigabytes(pulse.memoryUsedBytes)) of \(gigabytes(pulse.totalMemoryBytes)) GB"
    }

    /// Free space, said the way the memory caption says memory: the number you
    /// would act on first, out of the number it sits in.
    var diskSpaceCaption: String {
        guard let diskSpace else { return "Reading…" }
        return "\(gigabytes(diskSpace.freeBytes)) of \(gigabytes(diskSpace.totalBytes)) GB free"
    }

    var memoryCaption: String {
        var parts = [memorySizeCaption]
        if pulse.swapUsedBytes > 0 {
            parts.append("\(HogFormat.memory(pulse.swapUsedBytes)) swapped")
        }
        if pulse.pressure != .unknown {
            parts.append("pressure \(pulse.pressure.label)")
        }
        return parts.joined(separator: " · ")
    }

    var swapRateCaption: String? {
        let inRate = pulse.swapInBytesPerSec
        let outRate = pulse.swapOutBytesPerSec
        guard inRate >= 1024 || outRate >= 1024 else { return nil }
        if outRate > inRate { return "swapping out \(HogFormat.rate(outRate))" }
        return "swapping in \(HogFormat.rate(inRate))"
    }

    /// Who the machine's CPU belongs to, and how much of it we cannot see.
    /// Returns nil when there is nothing interesting to say (an idle machine
    /// where every CPU percent is 0 and every process is readable), so the
    /// panel can hide the line instead of printing "0% · 0% (0 processes not
    /// readable)".
    var attributionCaption: String? {
        let visible = HogFormat.percent(pulse.visibleCpuPercent / 100)
        let rest = HogFormat.percent(pulse.invisibleCpuPercent / 100)
        let unreadable = pulse.unreadableProcessCount
        // A boring line is "0% attributed to N visible processes · 0% other …"
        // — hide the whole row unless at least one of the three numbers is
        // doing some work.
        if pulse.visibleCpuPercent <= 0,
           pulse.invisibleCpuPercent <= 0,
           unreadable == 0 { return nil }
        var pieces = ["\(visible) attributed to \(HogFormat.count(pulse.readableProcessCount)) visible processes"]
        if pulse.invisibleCpuPercent > 0 || unreadable > 0 {
            pieces.append("\(rest) other users, root and kernel (\(HogFormat.count(unreadable)) not readable)")
        }
        return pieces.joined(separator: " · ")
    }

    var scaleLegend: String {
        switch cpuScale {
        case .perCore: return "Rows: % of one core.\u{00A0} Header: % of all cores."
        case .machineShare: return "Rows and header: % of all cores."
        }
    }

    var coverageNote: String {
        // Nothing is said about what "100% CPU" means on the live view.  The
        // only CPU on the page is the header meter, which is always the whole
        // machine; repeating the per-core rule there reads as a correction to
        // a number nobody is looking at.
        if window == .now { return "Live snapshot." }
        guard let coverage = selectedHistory?.coverage else { return "" }
        guard coverage.tickCount > 0 else {
            return "History starts when Hog Hunter is open.\u{00A0} Turn on Launch at Login in Settings for a full day."
        }
        let windowLabel = window == .day ? "24 h" : "hour"
        return "Sampled \(HogFormat.duration(coverage.sampledSeconds)) of the last \(windowLabel)."
    }

    /// The process or app name and CPU used by the live summaries.
    struct TopHog {
        var name: String
        var cpuPercent: Double
    }

    /// The busiest process or app, or nil when nothing is busy enough --
    /// including before the first two samples, when every row still reads 0%.
    ///
    /// The latest full snapshot keeps this independent of Activity's sort,
    /// time window and row limit.  Only the winning key's name is resolved.
    var currentTopHog: TopHog? {
        if grouping == .processes {
            guard let top = lastProcesses.max(by: { $0.cpuPercent < $1.cpuPercent }), top.cpuPercent >= 1 else {
                return nil
            }
            let name = resolver.resolve([top.key], samples: samples)[top.key]?.displayName ?? top.name
            return TopHog(name: name, cpuPercent: top.cpuPercent)
        }
        guard let top = lastGroups.max(by: { $0.cpuPercent < $1.cpuPercent }), top.cpuPercent >= 1 else {
            return nil
        }
        let anchor = Self.anchorKey(top)
        let name = resolver.resolve([anchor], samples: samples)[anchor]?.displayName ?? top.name
        return TopHog(name: name, cpuPercent: top.cpuPercent)
    }

    private var machinePercentLabel: String {
        HogFormat.percent(pulse.cpuPercent / 100)
    }

    private var machinePercentHelp: String {
        "CPU across all \(pulse.coreCount) cores."
    }

    var menuBarLabel: String {
        switch menuBarLabelMode {
        case .historyBars, .machinePercent, .sparkline:
            return machinePercentLabel
        case .topHogName:
            guard let top = currentTopHog else { return machinePercentLabel }
            let name = Self.truncated(top.name)
            return "\(name) \(HogFormat.cpu(top.cpuPercent, scale: cpuScale, coreCount: pulse.coreCount))"
        }
    }

    var menuBarHelp: String {
        switch menuBarLabelMode {
        case .historyBars:
            return "Last 14 minutes CPU history and live load across all \(pulse.coreCount) cores."
        case .machinePercent:
            return machinePercentHelp
        case .sparkline:
            return "Live CPU activity sparkline across all \(pulse.coreCount) cores."
        case .topHogName:
            // The label silently falls back to the machine percentage when no
            // row is busy, so the help has to fall back with it or it names a
            // scale the number is not on.
            guard currentTopHog != nil else { return machinePercentHelp }
            switch cpuScale {
            case .perCore: return "Busiest app, as % of one core."
            case .machineShare: return "Busiest app, as % of all \(pulse.coreCount) cores."
            }
        }
    }

    /// What VoiceOver reads for the menu bar item: the live number, untruncated.
    /// `menuBarHelp` is already spoken as the hint by `.help`, so repeating it
    /// as the value would say the same sentence twice and the number never.
    var menuBarAccessibilityValue: String {
        switch menuBarLabelMode {
        case .historyBars, .machinePercent, .sparkline:
            return machinePercentLabel
        case .topHogName:
            guard let top = currentTopHog else { return machinePercentLabel }
            return "\(top.name) \(HogFormat.cpu(top.cpuPercent, scale: cpuScale, coreCount: pulse.coreCount))"
        }
    }

    /// Publishes the status-item picture.  Called from a sample and from the
    /// settings that change the label, not from the store's other publishes.
    func refreshMenuBar(now: Date = Date()) {
        let sampledAt = pulse.sampledAt == .distantPast ? now : pulse.sampledAt
        menuBarStatus.submit(
            MenuBarPicture.capture(
                mode: menuBarLabelMode,
                showIcon: showMenuBarIcon,
                showPercent: showMenuBarPercent,
                cpuPercent: pulse.cpuPercent,
                history: cpuMinuteHistory,
                samples: recentCpuPercents,
                label: menuBarLabel,
                help: menuBarHelp,
                accessibility: menuBarAccessibilityValue,
                at: sampledAt,
                appearance: .current
            ),
            now: now
        )
    }

    private func refreshMenuBarIfReady() {
        guard !loadingSettings, !applyingInfisical else { return }
        refreshMenuBar()
    }

    private func observeMenuBarAppearance() {
        // AppKit exposes effectiveAppearance through KVO, not a notification.
        // Retain the observation so a theme change refreshes a static label.
        menuBarAppearanceObserver = NSApplication.shared.observe(\.effectiveAppearance) { [weak self] _, _ in
            Task { @MainActor in
                self?.refreshMenuBar()
            }
        }
    }

    /// Keeps the menu bar from growing without limit when an app has a long
    /// name.  About fourteen characters is as much as the bar can spare.
    static func truncated(_ name: String, limit: Int = 14) -> String {
        guard name.count > limit else { return name }
        return String(name.prefix(limit - 1)).trimmingCharacters(in: .whitespaces) + "\u{2026}"
    }

    private func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        if value == value.rounded() { return String(format: "%.0f", value) }
        return String(format: "%.1f", value)
    }

    // MARK: - Actions

    func quit(_ row: HogRow, force: Bool) {
        lastError = nil
        lastNotice = nil
        let outcome = ProcessControl.quit(row, force: force)
        // Often not a failure at all -- "Quit 1, skipped Safari is a system
        // process." is a summary -- so it does not go in the red channel.
        // But a quit that acted on nothing (everything blocked, changed, or
        // failed -- including the history-row case where there was nothing
        // live to act on at all) is a failure, and belongs in the red channel.
        if outcome.actedOn == 0 {
            lastError = outcome.message
        } else {
            lastNotice = outcome.message
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            self?.tick()
        }
    }

    func tame(_ row: HogRow) {
        lastError = nil
        lastNotice = nil
        let outcome = ProcessControl.tame(
            members: row.keys, fallbackName: row.name, strength: currentTameStrength
        )
        if outcome.actedOn > 0 {
            lastNotice = "Slowed down \(row.name) so it uses less of the Mac."
        } else {
            lastError = outcome.message ?? "Could not tame \(row.name)."
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.tick()
        }
    }

    func untame(_ row: HogRow) {
        lastError = nil
        lastNotice = nil
        let outcome = ProcessControl.untame(members: row.keys, fallbackName: row.name)
        if outcome.actedOn > 0 {
            lastNotice = "Restored priority for \(row.name)."
        } else {
            lastError = outcome.message ?? "Could not restore priority for \(row.name)."
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            self?.tick()
        }
    }

    // MARK: - Activity Focus

    /// The Tame strength Settings currently holds.  It is read at the
    /// moment Tame is used, so changing it never reapplies anything to a
    /// process that is already slowed.
    var currentTameStrength: ProcessControl.TameStrength {
        ActivityFocusSettings.load(from: defaults).tameStrength
    }

    /// Whether Prioritize can start on this Mac, from the live
    /// backend's own reversibility derivation at the saved strength —
    /// never a stored flag.  The interface reads this where the
    /// action would appear, so an unavailable Prioritize is shown as
    /// unavailable, with the derivation's reason, instead of being
    /// offered and refused at click time.
    var focusStartAvailability: ActivityFocusLiveBackend.StartAvailability {
        ActivityFocusLiveBackend.startAvailability(
            strength: ActivityFocusSettings.load(from: defaults).prioritizeStrength
        )
    }

    /// Prioritizes this row's app:  eligible competing processes are
    /// lowered through the Focus engine, for this one target only.  The
    /// row's own processes are never changed — Prioritize gives the
    /// target its edge by lowering the competition, never by raising
    /// the target.
    func prioritize(_ row: HogRow) {
        lastError = nil
        lastNotice = nil
        guard let primary = row.keys.first, let targetSample = samples[primary] else {
            lastError = "That row has no live process to prioritize."
            return
        }
        let settings = ActivityFocusSettings.load(from: defaults)
        if case .unavailable(let reason) = ActivityFocusLiveBackend.startAvailability(
            strength: settings.prioritizeStrength
        ) {
            lastError = "Prioritize is unavailable: \(reason)"
            return
        }
        let target = ActivityFocus.Identity(
            pid: primary.pid, startTime: primary.startTime, uid: targetSample.uid
        )
        let outcomes = focus.start(
            target: target, targetName: row.name,
            candidates: focusCandidates(excluding: row), settings: settings
        )
        if focus.isActive {
            lastNotice = "Prioritizing \(row.name).\u{00A0} Eligible competing processes were lowered; \(row.name) itself was not changed."
        } else if outcomes.isEmpty {
            lastError = "Nothing could be lowered for \(row.name)."
        } else {
            lastError = Self.focusLine(for: outcomes[0])
        }
    }

    /// Ends the running session:  only this session's changes are put
    /// back, and the report says plainly about any that could not be.
    func endPriority() {
        let outcomes = focus.stop()
        if outcomes.isEmpty {
            lastNotice = "Prioritize ended."
        }
    }

    /// Dismisses the Focus report once the owner has read it.
    func clearFocusReport() {
        focusLaunchNote = nil
        focus.acknowledgeReport()
    }

    /// The bounded competitor set for one target:  the heaviest current
    /// processes, each marked excluded when a protection applies.  The
    /// engine skips an excluded candidate and names the reason, so the
    /// report shows the whole scope that was considered.
    private func focusCandidates(excluding targetRow: HogRow) -> [ActivityFocus.Candidate] {
        let targetKeys = Set(targetRow.keys)
        let frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        let heavy = lastProcesses
            .filter { $0.hasBaseline && $0.cpuPercent >= 10 }
            .sorted { $0.cpuPercent > $1.cpuPercent }
            .prefix(12)
        return heavy.map { sample in
            var reason: String?
            if targetKeys.contains(sample.key) {
                reason = "the chosen app or one of its helpers"
            } else if sample.key.pid == frontmostPID {
                reason = "the foreground app"
            } else if let block = ProcessControl.blockReason(
                pid: sample.key.pid, uid: sample.uid, name: sample.name
            ) {
                reason = block
            } else if sample.isTamed {
                reason = "already slowed by Tame; Focus never changes a Tame setting"
            }
            return ActivityFocus.Candidate(
                identity: ActivityFocus.Identity(
                    pid: sample.key.pid, startTime: sample.key.startTime, uid: sample.uid
                ),
                name: sample.name,
                isExcluded: reason != nil,
                exclusionReason: reason
            )
        }
    }

    /// One outcome as one report line.  The engine's own words carry the
    /// restores, the skips and the refusals; an applied change is
    /// described from its record.
    static func focusLine(for outcome: ActivityFocus.Outcome) -> String {
        switch outcome {
        case .applied(let change, let note):
            var line = "\(change.name): \(ActivityFocusSession.summary(of: change))."
            if let note, !note.isEmpty { line += "\u{00A0} \(note)" }
            return line
        case .restored(let text), .skipped(let text), .failed(let text),
             .notReversible(let text):
            return text
        }
    }

    /// Puts back what a crashed or quit run of Focus left changed, once,
    /// at launch.  A session never resumes:  recovery only reconciles
    /// the journal, and its outcomes become the report.
    private func recoverFocusJournal() {
        switch ActivityFocusJournalStore().contents() {
        case .journal(let journal) where !journal.entries.isEmpty:
            _ = focus.recoverOnLaunch()
        case .unreadable:
            // The controller refuses every change while the journal
            // cannot be read; say so where the owner will see it.
            focusLaunchNote = "The Focus record could not be read, so Focus changed nothing.\u{00A0} A previous session may have changes that were never put back."
        case .missing, .journal(_):
            break
        }
    }

    /// Quitting ends a running session the same way stopping it does:
    /// only this session's changes are put back.  A quit that is forced
    /// past this is covered by the journal and the next launch's
    /// recovery instead.
    @objc private func applicationWillTerminate() {
        _ = focus.stop()
    }

    func toggleLoginItem() {
        loginItemError = nil
        do {
            try loginItemRegistrar(!launchesAtLogin)
            refreshLoginItem()
        } catch {
            loginItemError = error.localizedDescription
        }
    }

    /// Sets the login item to a state rather than flipping it, so a phone that
    /// asks for what the Mac already has changes nothing.  The result is read
    /// back, so a registration the system refused leaves the old state showing.
    func setLoginItem(_ enabled: Bool) {
        refreshLoginItem()
        guard enabled != launchesAtLogin else { return }
        toggleLoginItem()
    }

    private func refreshLoginItem() {
        launchesAtLogin = loginItemIsEnabled()
    }

    // MARK: - Settings

    private func loadSettings() {
        loadingSettings = true
        defer {
            loadingSettings = false
            // The mirror is told what the Mac starts in, so the first reply
            // to a phone describes the Mac's own state.
            syncViewStateMirror()
            refreshMenuBar()
        }
        if let raw = defaults.string(forKey: Key.window), let value = TimeWindow(rawValue: raw) { window = value }
        if let raw = defaults.string(forKey: Key.grouping), let value = HogGrouping(rawValue: raw) { grouping = value }
        if let raw = defaults.string(forKey: Key.sort), let value = HogSort(rawValue: raw) { sort = value }
        sortAscending = defaults.bool(forKey: Key.sortAscending)
        if let raw = defaults.string(forKey: Key.cpuScale), let value = CpuScale(rawValue: raw) { cpuScale = value }
        if let raw = defaults.string(forKey: Key.menuBarLabelMode), let value = MenuBarLabelMode(rawValue: raw) {
            menuBarLabelMode = value
        }
        if defaults.object(forKey: Key.showMenuBarIcon) != nil {
            showMenuBarIcon = defaults.bool(forKey: Key.showMenuBarIcon)
        }
        if defaults.object(forKey: Key.showMenuBarPercent) != nil {
            showMenuBarPercent = defaults.bool(forKey: Key.showMenuBarPercent)
        }
        if let raw = defaults.string(forKey: Key.appearance), let value = AppearanceChoice(rawValue: raw) {
            appearance = value
        }
        // Previously persisted effective values may belong to a different project.
        // Hold scoped values until bootstrap confirms their target, including offline launches.
        let savedProject = defaults.string(forKey: Key.infisicalProjectId)
        if savedProject == nil || savedProject == InfisicalStore.localProjectId || savedProject == infisical.snapshot.projectId {
            migratedSettingsReady = true
            loadMigratedSettings()
        }
        alertsEnabled = defaults.object(forKey: Key.alertsEnabled) as? Bool ?? false
        shareWithIPhone = defaults.object(forKey: Key.shareWithIPhone) as? Bool ?? false
        allowRemoteQuit = defaults.object(forKey: Key.allowRemoteQuit) as? Bool ?? false
        allowRemoteClean = defaults.object(forKey: Key.allowRemoteClean) as? Bool ?? false
        allowRemoteEdit = defaults.object(forKey: Key.allowRemoteEdit) as? Bool ?? false
        allowRemoteMaintain = defaults.object(forKey: Key.allowRemoteMaintain) as? Bool ?? false
        allowRemoteServerStatus = defaults.object(forKey: Key.allowRemoteServerStatus) as? Bool ?? false
        allowRemoteServerControl = defaults.object(forKey: Key.allowRemoteServerControl) as? Bool ?? false
        let bgInterval = defaults.double(forKey: Key.backgroundRefreshInterval)
        if bgInterval >= 1 { backgroundRefreshInterval = bgInterval }
        migrateRenamedKeys()
        clearRetiredKeys()
        if let code = defaults.string(forKey: Key.companionCode), !code.isEmpty {
            companionCode = code
        } else {
            companionCode = CompanionToken.make()
            defaults.set(companionCode, forKey: Key.companionCode)
        }
        if let peer = defaults.string(forKey: Key.companionPeerID), !peer.isEmpty {
            companionPeerID = peer
        } else {
            companionPeerID = UUID().uuidString
            defaults.set(companionPeerID, forKey: Key.companionPeerID)
        }
    }

    // MARK: - Infisical SOT

    private func loadMigratedSettings() {
        let interval = defaults.double(forKey: Key.refreshInterval)
        if interval.isFinite, interval >= 1 { refreshInterval = interval }
        let threshold = defaults.double(forKey: Key.alertThresholdPercent)
        if threshold.isFinite, threshold >= 100 { alertThresholdPercent = threshold }
        let sustained = defaults.integer(forKey: Key.alertSustainedMinutes)
        if sustained >= 1 { alertSustainedMinutes = sustained }
        if let webhook = defaults.string(forKey: Key.alertWebhookURL) { alertWebhookURL = webhook }
    }

    /// Replace project-derived effective values on target changes.  Same-target
    /// refreshes retain local fallback and last-known-good values for absent keys.
    private func applyInfisicalOverrides() {
        let snapshot = infisical.snapshot
        guard let projectId = snapshot.projectId else { return }
        // Unscoped settings are local; never infer a remote project for them.
        let previous = defaults.string(forKey: Key.infisicalProjectId) ?? InfisicalStore.localProjectId
        let sameTarget = previous == projectId
        // A Settings window edit whose `defaultsChanged` has not run yet would
        // otherwise be overwritten by the `persist()` below with no write.
        if sameTarget, appliedInfisicalProjectId != nil { adoptSettingsWindowEdits() }
        // On the same target, a knob with a write still going out keeps this
        // Mac's newer value:  the refresh may have read Infisical before that
        // write landed (HH-273).  A target switch resets everything.
        let pending = sameTarget ? pendingKnobWrites : []
        applyingInfisical = true
        if !sameTarget {
            refreshInterval = 5
            alertThresholdPercent = 300
            alertSustainedMinutes = 5
            alertWebhookURL = ""
            alerts.resetPolicy()
        } else if appliedInfisicalProjectId == nil {
            loadMigratedSettings()
        }
        let values = snapshot.values
        if !pending.contains(InfisicalKey.refreshInterval),
           let raw = values[InfisicalKey.refreshInterval], let interval = Double(raw), interval.isFinite, interval >= 1 {
            refreshInterval = interval
        }
        if !pending.contains(InfisicalKey.alertThresholdPercent),
           let raw = values[InfisicalKey.alertThresholdPercent], let threshold = Double(raw), threshold.isFinite, threshold >= 100 {
            alertThresholdPercent = threshold
        }
        if !pending.contains(InfisicalKey.alertSustainedMinutes),
           let raw = values[InfisicalKey.alertSustainedMinutes], let sustained = Int(raw), sustained >= 1 {
            alertSustainedMinutes = sustained
        }
        // Empty/absent webhooks preserve same-target fallback only.  A project
        // switch has already discarded the previous target's webhook above.
        if !pending.contains(InfisicalKey.alertWebhookURL),
           let webhook = values[InfisicalKey.alertWebhookURL], !webhook.isEmpty {
            alertWebhookURL = webhook
        }
        appliedInfisicalProjectId = projectId
        migratedSettingsReady = true
        applyingInfisical = false
        persist()
        defaults.set(projectId, forKey: Key.infisicalProjectId)
    }

    @objc private func infisicalDidRefresh() {
        // InfisicalSettings posts on MainActor.  Apply synchronously before a
        // successful save returns, so no sampler tick can see the previous target.
        applyInfisicalOverrides()
    }

    /// Write-through for a migrated knob changed in code or by the phone.
    /// Loading and Infisical applies never write; see `sendKnobToInfisical`.
    private func writeThroughInfisical(key: String) {
        guard !loadingSettings, !applyingInfisical else { return }
        sendKnobToInfisical(key)
    }

    /// The Settings window edits Active Refresh, CPU Above and the alert's
    /// minutes through `@AppStorage`, so an edit reaches the store as a
    /// difference between the defaults and the store.  It is adopted here and
    /// written through to Infisical like any other admin save (HH-272).  Only
    /// a value that differs counts, so `persist()` and an Infisical apply,
    /// which leave the two equal, write nothing.  The webhook is a secret and
    /// is not written from the Settings window.
    private func adoptSettingsWindowEdits() {
        guard migratedSettingsReady else { return }
        let wasLoading = loadingSettings
        loadingSettings = true
        defer { loadingSettings = wasLoading }
        let interval = defaults.double(forKey: Key.refreshInterval)
        if interval.isFinite, interval >= 1, interval != refreshInterval {
            refreshInterval = interval
            sendKnobToInfisical(InfisicalKey.refreshInterval)
        }
        let threshold = defaults.double(forKey: Key.alertThresholdPercent)
        if threshold.isFinite, threshold >= 100, threshold != alertThresholdPercent {
            alertThresholdPercent = threshold
            sendKnobToInfisical(InfisicalKey.alertThresholdPercent)
        }
        let sustained = defaults.integer(forKey: Key.alertSustainedMinutes)
        if sustained >= 1, sustained != alertSustainedMinutes {
            alertSustainedMinutes = sustained
            sendKnobToInfisical(InfisicalKey.alertSustainedMinutes)
        }
        // The webhook is a secret and is not written to Infisical from the
        // Settings window; only the phone's checked https address is.  It is
        // still adopted here, so an apply's `persist()` cannot drop the edit.
        if let webhook = defaults.string(forKey: Key.alertWebhookURL), webhook != alertWebhookURL {
            alertWebhookURL = webhook
        }
    }

    /// The newest write of each knob, so the next one waits for it.
    private var knobWriteTasks: [String: Task<Void, Never>] = [:]
    /// Knobs with a write not yet finished.  A same-target refresh does not
    /// apply over them, because it may have read Infisical before the write
    /// landed (HH-273).
    private(set) var pendingKnobWrites: Set<String> = []
    /// How long a knob write waits for further edits, so a slider drag or a
    /// held stepper sends one value.
    nonisolated static let knobWriteDebounceNanoseconds: UInt64 = 300_000_000

    /// Sends a knob's current value to Infisical on that knob's own chain
    /// (HH-272).  A newer edit cancels an older write that has not started and
    /// waits for one that has, so the latest value always lands last.  The
    /// value is read when the write goes out, and the connection is the one
    /// current at the edit, so a queued edit never follows a switch to another
    /// project.  A started write runs to the end:  the server may already have
    /// taken it.  A failed write keeps the local value (the app stays usable
    /// offline), surfaces on `InfisicalSettings.lastError` for the Advanced
    /// tab, and the next successful refresh re-asserts the Infisical value.
    /// Nothing is sent while Infisical is not configured.
    private func sendKnobToInfisical(_ key: String) {
        guard infisical.isConfigured else { return }
        let expectedGeneration = infisical.connectionGeneration
        let infisical = infisical
        let previous = knobWriteTasks[key]
        previous?.cancel()
        pendingKnobWrites.insert(key)
        knobWriteTasks[key] = Task { [weak self] in
            // A newer edit can cancel this write during its wait.  It still
            // waits for the older write before it ends, so the next write,
            // which waits for this one, never overtakes a write still going out.
            let debounced = (try? await Task.sleep(nanoseconds: Self.knobWriteDebounceNanoseconds)) != nil
            _ = await previous?.value
            guard debounced, !Task.isCancelled, let self else { return }
            guard let value = self.infisicalValue(forKnob: key) else {
                self.pendingKnobWrites.remove(key)
                return
            }
            _ = try? await Task {
                try await infisical.set(value, forKey: key, expectedGeneration: expectedGeneration)
            }.value
            if Task.isCancelled { return }
            self.pendingKnobWrites.remove(key)
        }
    }

    /// A knob's current value in the form Infisical holds it.
    private func infisicalValue(forKnob key: String) -> String? {
        switch key {
        case InfisicalKey.refreshInterval: return Self.infisicalNumber(refreshInterval)
        case InfisicalKey.alertThresholdPercent: return Self.infisicalNumber(alertThresholdPercent)
        case InfisicalKey.alertSustainedMinutes: return String(alertSustainedMinutes)
        case InfisicalKey.alertWebhookURL: return alertWebhookURL
        default: return nil
        }
    }

    /// The settings the app writes to Infisical itself, for Push:  the
    /// Maintain store's, and Active Refresh, CPU Above and the alert's minutes
    /// on their own chains.  Push hands one over only when Infisical is
    /// missing it.
    func infisicalSeedOwners() -> [String: InfisicalSeedOwner] {
        var owners = maintain.infisicalSeedOwners()
        for key in [InfisicalKey.refreshInterval, InfisicalKey.alertThresholdPercent, InfisicalKey.alertSustainedMinutes] {
            owners[key] = InfisicalSeedOwner(save: { [weak self] in self?.sendKnobToInfisical(key) })
        }
        return owners
    }

    /// The Advanced tab's Push Current Values (HH-271; `InfisicalSeed` has the
    /// rules).  Every setting the app writes itself, Active Refresh, CPU Above
    /// and the alert's minutes included since HH-272, goes to its own writer.
    /// The cleaning regimen's local values seed a regimen setting Infisical is
    /// missing; they are read when Push reaches it, so a Cleanup Frequency
    /// edit made during Push is the one seeded.
    /// - Parameter regimen:  the local regimen, injectable for tests.
    func pushToInfisical(
        expectedGeneration: UUID,
        regimen: () -> CleanRegimen = { CleanRegimen.load() }
    ) async throws -> InfisicalSeed.Result {
        try await InfisicalSeed.push(
            infisical: infisical,
            owners: infisicalSeedOwners(),
            localFallbacks: { Self.regimenSeedValues(regimen().sanitized()) },
            expectedGeneration: expectedGeneration
        )
    }

    /// The regimen settings in the form Infisical holds them.  Each key is
    /// the one its `CleanRegimen.effective*` reader falls back from.
    nonisolated static func regimenSeedValues(_ regimen: CleanRegimen) -> [String: String] {
        [
            InfisicalKey.regimenIntervalHours: infisicalNumber(regimen.intervalHours),
            InfisicalKey.regimenTargetsPerChunk: String(regimen.targetsPerChunk),
            InfisicalKey.regimenChunkPauseSeconds: infisicalNumber(regimen.chunkPauseSeconds),
            InfisicalKey.regimenPressuredTargetsPerChunk: String(regimen.pressuredTargetsPerChunk),
            InfisicalKey.regimenPressuredChunkPauseSeconds: infisicalNumber(regimen.pressuredChunkPauseSeconds),
            InfisicalKey.regimenExpensiveTierFreeGb: infisicalNumber(regimen.expensiveTierFreeGB),
        ]
    }

    /// A whole number without a fraction ("5"), else the full value ("2.5"),
    /// so a fractional value is never rounded.  Never traps:  a value that is
    /// not finite or too large for `Int` keeps its `Double` text.
    nonisolated static func infisicalNumber(_ value: Double) -> String {
        guard value.isFinite, value == value.rounded(), abs(value) < 1e15 else { return String(value) }
        return String(Int(value))
    }

    private func persist() {
        guard !loadingSettings, !applyingInfisical else { return }
        defaults.set(window.rawValue, forKey: Key.window)
        defaults.set(grouping.rawValue, forKey: Key.grouping)
        defaults.set(sort.rawValue, forKey: Key.sort)
        defaults.set(sortAscending, forKey: Key.sortAscending)
        defaults.set(cpuScale.rawValue, forKey: Key.cpuScale)
        defaults.set(menuBarLabelMode.rawValue, forKey: Key.menuBarLabelMode)
        defaults.set(showMenuBarIcon, forKey: Key.showMenuBarIcon)
        defaults.set(showMenuBarPercent, forKey: Key.showMenuBarPercent)
        if migratedSettingsReady {
            defaults.set(refreshInterval, forKey: Key.refreshInterval)
            defaults.set(alertThresholdPercent, forKey: Key.alertThresholdPercent)
            defaults.set(alertSustainedMinutes, forKey: Key.alertSustainedMinutes)
            defaults.set(alertWebhookURL, forKey: Key.alertWebhookURL)
        }
        defaults.set(alertsEnabled, forKey: Key.alertsEnabled)
        defaults.set(appearance.rawValue, forKey: Key.appearance)
        defaults.set(shareWithIPhone, forKey: Key.shareWithIPhone)
        defaults.set(allowRemoteQuit, forKey: Key.allowRemoteQuit)
        defaults.set(allowRemoteClean, forKey: Key.allowRemoteClean)
        defaults.set(allowRemoteEdit, forKey: Key.allowRemoteEdit)
        defaults.set(allowRemoteMaintain, forKey: Key.allowRemoteMaintain)
        defaults.set(allowRemoteServerStatus, forKey: Key.allowRemoteServerStatus)
        defaults.set(allowRemoteServerControl, forKey: Key.allowRemoteServerControl)
        defaults.set(backgroundRefreshInterval, forKey: Key.backgroundRefreshInterval)
    }

    /// Keeps the server's copy of the view state in step with the published
    /// properties, so the reply to a phone's view change describes the Mac's
    /// own state and not a default.
    private func syncViewStateMirror() {
        viewStateMirror.value = CompanionViewState(
            window: window,
            grouping: grouping,
            cpuScale: cpuScale,
            sort: sort,
            sortAscending: sortAscending
        )
    }

    // MARK: - Test hooks
    //  Internal, not private, so `CompanionTests` can drive the exact sequence
    //  the "Pair this iPhone?" alert uses without a modal in the test process.

    func setLoadingSettingsForTest(_ value: Bool) { loadingSettings = value }
    func setSampleInFlightForTest(_ value: Bool) { sampleInFlight.value = value }
    func setDiskSpaceForTest(_ space: DiskSpace?) { diskSpace = space }
    func persistForTest() { persist() }

    #if DEBUG
    /// Populates actual panel bindings from one synthetic sampler result.
    /// The test host is the only caller; release builds contain no entry point.
    func applyLayoutSnapshotForTest(_ snapshot: Snapshot, cpuHistory: [Double], diskSpace: DiskSpace) {
        guard ApplicationRunMode.current == .unitTests else { return }
        apply(snapshot)
        self.diskSpace = diskSpace
        let values = Array(cpuHistory.suffix(CpuMinuteHistory.count))
        let currentMinute = Int(floor(snapshot.pulse.sampledAt.timeIntervalSince1970 / 60))
        var history = CpuMinuteHistory()
        for (index, value) in values.enumerated() {
            let minute = currentMinute - values.count + index + 1
            history.record(percent: value, at: Date(timeIntervalSince1970: Double(minute * 60)))
        }
        cpuMinuteHistory = history
        recentCpuPercents = values
        refreshMenuBar()
    }
    #endif

    /// Asks for notification permission the moment alerts are switched on, and
    /// never before.  The Settings path goes through `defaultsChanged`.
    private func alertsSwitched() {
        guard !loadingSettings, alertsEnabled else { return }
        alerts.requestAuthorization()
    }

    /// Picks up changes a Settings view made through `@AppStorage` on the same
    /// keys.  Values are only assigned when they actually differ, so this
    /// cannot loop against `persist()`.
    @objc private func defaultsChanged() {
        Task { @MainActor [weak self] in
            guard let self, !self.loadingSettings else { return }
            self.loadingSettings = true
            defer {
                self.loadingSettings = false
                self.refreshMenuBar()
            }
            if let raw = self.defaults.string(forKey: Key.window),
               let value = TimeWindow(rawValue: raw), value != self.window {
                self.window = value
            }
            if let raw = self.defaults.string(forKey: Key.grouping),
               let value = HogGrouping(rawValue: raw), value != self.grouping {
                self.grouping = value
            }
            if let raw = self.defaults.string(forKey: Key.sort),
               let value = HogSort(rawValue: raw), value != self.sort {
                self.sort = value
            }
            let ascending = self.defaults.bool(forKey: Key.sortAscending)
            if ascending != self.sortAscending {
                self.sortAscending = ascending
            }
            if let raw = self.defaults.string(forKey: Key.cpuScale),
               let value = CpuScale(rawValue: raw), value != self.cpuScale {
                self.cpuScale = value
            }
            if let raw = self.defaults.string(forKey: Key.menuBarLabelMode),
               let value = MenuBarLabelMode(rawValue: raw), value != self.menuBarLabelMode {
                self.menuBarLabelMode = value
            }
            if self.defaults.object(forKey: Key.showMenuBarIcon) != nil {
                let val = self.defaults.bool(forKey: Key.showMenuBarIcon)
                if val != self.showMenuBarIcon { self.showMenuBarIcon = val }
            }
            if self.defaults.object(forKey: Key.showMenuBarPercent) != nil {
                let val = self.defaults.bool(forKey: Key.showMenuBarPercent)
                if val != self.showMenuBarPercent { self.showMenuBarPercent = val }
            }
            if let raw = self.defaults.string(forKey: Key.appearance),
               let value = AppearanceChoice(rawValue: raw), value != self.appearance {
                self.appearance = value
            }
            // Active Refresh, CPU Above and the alert's minutes:  adopted and
            // written through to Infisical (HH-272).
            self.adoptSettingsWindowEdits()
            let bgInterval = self.defaults.double(forKey: Key.backgroundRefreshInterval)
            if bgInterval >= 1, bgInterval != self.backgroundRefreshInterval {
                self.backgroundRefreshInterval = bgInterval
            }
            let enabled = self.defaults.object(forKey: Key.alertsEnabled) as? Bool ?? false
            if enabled != self.alertsEnabled {
                self.alertsEnabled = enabled
                if enabled { self.alerts.requestAuthorization() }
            }
            let sharing = self.defaults.object(forKey: Key.shareWithIPhone) as? Bool ?? false
            if sharing != self.shareWithIPhone {
                self.shareWithIPhone = sharing
            }
            let remoteQuit = self.defaults.object(forKey: Key.allowRemoteQuit) as? Bool ?? false
            if remoteQuit != self.allowRemoteQuit {
                self.allowRemoteQuit = remoteQuit
            }
            let remoteClean = self.defaults.object(forKey: Key.allowRemoteClean) as? Bool ?? false
            if remoteClean != self.allowRemoteClean {
                self.allowRemoteClean = remoteClean
            }
            let remoteEdit = self.defaults.object(forKey: Key.allowRemoteEdit) as? Bool ?? false
            if remoteEdit != self.allowRemoteEdit {
                self.allowRemoteEdit = remoteEdit
            }
            let remoteMaintain = self.defaults.object(forKey: Key.allowRemoteMaintain) as? Bool ?? false
            if remoteMaintain != self.allowRemoteMaintain {
                self.allowRemoteMaintain = remoteMaintain
            }
            let remoteServer = self.defaults.object(forKey: Key.allowRemoteServerStatus) as? Bool ?? false
            if remoteServer != self.allowRemoteServerStatus {
                self.allowRemoteServerStatus = remoteServer
            }
            let remoteServerControl = self.defaults.object(forKey: Key.allowRemoteServerControl) as? Bool ?? false
            if remoteServerControl != self.allowRemoteServerControl {
                self.allowRemoteServerControl = remoteServerControl
            }
        }
    }

    // MARK: - Companion Handlers

    private func setupCompanionHandlers() {
        companionDevices.onChange { [weak self] in
            Task { @MainActor [weak self] in self?.refreshPairedDevices() }
        }
        companionServer.allowRemoteQuit = allowRemoteQuit
        companionServer.allowRemoteClean = allowRemoteClean
        companionServer.allowRemoteEdit = allowRemoteEdit
        companionServer.allowRemoteMaintain = allowRemoteMaintain
        companionServer.allowRemoteServerControl = serverControlEffective
        companionServer.allowRemoteServerStatus = allowRemoteServerStatus
        maintain.vpsStore.$configuredHost
            .sink { [companionServer] host in
                companionServer.serverConfigured = !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            .store(in: &maintainObservers)
        companionServer.onRemoteServerRefresh = { [weak self] device in
            Task { @MainActor [weak self] in self?.serverActions.refresh(device: device) }
        }
        companionServer.onRemoteServerAction = { [weak self] request, device, completion in
            Task { @MainActor [weak self] in
                guard let self else { return completion((500, Data("{\"error\": \"Store unavailable\"}".utf8))) }
                completion(await self.serverActions.perform(request, device: device))
            }
        }
        companionServer.onServerControlRefused = { device, path, outcome in
            CompanionServerActions.defaultAudit(.init(device: device, action: path, row: "", outcome: outcome))
        }
        companionServer.onRemotePair = { [weak self] deviceName, reply in
            Task { @MainActor in
                guard let self else { return reply(false) }
                reply(self.askToApprovePairing(deviceName: deviceName))
            }
        }
        companionServer.onRemoteQuit = { [weak self] target, force in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteQuit(target: target, force: force)
        }
        companionServer.onRemoteTame = { [weak self] target, action in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteTame(target: target, action: action)
        }
        companionServer.onRemoteClean = { [weak self] request, completion in
            guard let self else {
                completion((500, Data("{\"error\": \"Store unavailable\"}".utf8)))
                return
            }
            self.performRemoteClean(request: request, completion: completion)
        }
        companionServer.onRemoteCleanScan = { [weak self] request, completion in
            Task { @MainActor [weak self] in
                guard let self else { return completion((500, Data("{\"error\": \"Store unavailable\"}".utf8))) }
                completion(self.beginRemoteCleanScan(request))
            }
        }
        companionServer.onRemoteCleanReport = { [weak self] completion in
            Task { @MainActor [weak self] in
                guard let self else { return completion((500, Data("{\"error\": \"Store unavailable\"}".utf8))) }
                completion(self.remoteCleanReportReply())
            }
        }
        companionServer.onSnapshotServed = { [weak self] in
            // Each of these is refresh-on-demand: a fetch is the sign that a
            // phone is reading, and nothing here runs while none is.
            CompanionSnapshotBuilder.noteSnapshotServed()
            self?.refreshCompanionNetworkIfStale()
            self?.refreshCompanionMaintainIfStale()
            self?.refreshCompanionDrivesIfStale()
            self?.refreshCompanionTopAppsIfStale()
        }
        companionServer.onRemoteMaintainRun = { [weak self] kind in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteMaintainRun(kind: kind)
        }
        companionServer.onRemoteMaintainSettings = { [weak self] req in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteMaintainSettings(req)
        }
        companionServer.onRemoteCleanSettings = { [weak self] req in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteCleanSettings(req)
        }
        companionServer.onRemoteExclusionsUpdate = { [weak self] req in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteExclusionsUpdate(req)
        }
        companionServer.onRemoteViewUpdate = { [weak self] req in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteViewUpdate(req)
        }
        companionServer.onRemoteSettings = { [weak self] req in
            guard let self else {
                return (500, Data("{\"error\": \"Store unavailable\"}".utf8))
            }
            return self.performRemoteSettings(req)
        }
        companionServer.onRemoteSample = { [weak self] target, completion in
            guard let self else {
                completion((500, Data("{\"error\": \"Store unavailable\"}".utf8)))
                return
            }
            self.performRemoteSample(target: target, completion: completion)
        }
        NotificationCenter.default.addObserver(
            forName: .diskCleanerProgressChanged,
            object: nil,
            queue: .main
        ) { [weak self] note in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let runId: UUID
                let progress: CompanionCleanProgress
                if let update = note.object as? DiskCleanerProgressUpdate {
                    runId = update.runId
                    progress = update.progress
                } else if let legacyProgress = note.object as? CompanionCleanProgress {
                    runId = self.activeCleanRunId ?? UUID()
                    progress = legacyProgress
                } else {
                    return
                }
                self.activeCleanProgress = progress
                self.activeCleanRunId = runId
                self.publishCompanion()

                if !progress.isCleaning {
                    Task {
                        try? await Task.sleep(nanoseconds: 10_000_000_000)
                        await MainActor.run { [weak self] in
                            guard let self else { return }
                            // Only clear the run that scheduled this timer.
                            if self.activeCleanRunId == runId {
                                self.activeCleanProgress = nil
                                self.activeCleanRunId = nil
                                self.publishCompanion()
                            }
                        }
                    }
                }
            }
        }
    }

    /// Shows the "an iPhone wants to pair" alert.  The two boxes start at the
    /// current Settings values, and what the owner leaves ticked is saved
    /// back to Settings, so approving a phone is also where its powers are
    /// granted.  Main thread only.
    @MainActor
    private func askToApprovePairing(deviceName: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = "Pair \(deviceName)?"
        alert.informativeText = "\(deviceName) is asking to see Hog Hunter on this Mac.\u{00A0} Allow only a phone you own.\u{00A0} You can change these choices, or remove the phone, later in Settings > iPhone."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")

        let quitBox = NSButton(checkboxWithTitle: "Let it quit, tame or sample apps and processes", target: nil, action: nil)
        quitBox.state = allowRemoteQuit ? .on : .off
        let cleanBox = NSButton(checkboxWithTitle: "Let it run the disk cleaner", target: nil, action: nil)
        cleanBox.state = allowRemoteClean ? .on : .off
        let editBox = NSButton(checkboxWithTitle: "Let it change cleaner exclusions, the panel view and settings", target: nil, action: nil)
        editBox.state = allowRemoteEdit ? .on : .off
        let stack = NSStackView(views: [quitBox, cleanBox, editBox])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.frame = NSRect(x: 0, y: 0, width: 360, height: 66)
        alert.accessoryView = stack

        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        let approved = alert.runModal() == .alertFirstButtonReturn
        if approved {
            let wasLoading = loadingSettings
            loadingSettings = true
            allowRemoteQuit = quitBox.state == .on
            allowRemoteClean = cleanBox.state == .on
            allowRemoteEdit = editBox.state == .on
            loadingSettings = wasLoading
            //  Both didSets above called `persist()` while `loadingSettings` was
            //  still true, and `persist()` returns early in that state -- so the
            //  owner's answer never reached UserDefaults and both flags reverted
            //  at the next launch.  Persist now that the flag is restored.  The
            //  single `publishCompanion()` below replaces the one each didSet
            //  would have fired, so the snapshot is still rebuilt exactly once.
            persist()
            publishCompanion()
        }
        AppActivationManager.shared.updatePolicy()
        return approved
    }

    /// An exclusions change the Mac will not take, answered the way the view
    /// route answers one: the phone reads `status` and shows `message`.
    private static func rejectedExclusionsUpdate(_ message: String) -> (status: Int, body: Data) {
        let resp = CompanionExclusionsUpdateResponse(
            status: "rejected",
            excludedCategories: [],
            excludedPaths: [],
            message: message
        )
        return (400, (try? JSONEncoder().encode(resp)) ?? Data())
    }

    func performRemoteExclusionsUpdate(_ req: CompanionExclusionsUpdateRequest) -> (status: Int, body: Data) {
        // A category the Mac does not clean is refused rather than ignored.
        // A phone that was told "ok" would show a toggle the Mac never took,
        // which is the disagreement this route exists to remove.
        if let catId = req.toggleCategory, CleanCategory(rawValue: catId) == nil {
            return Self.rejectedExclusionsUpdate("The category must be one the Mac cleans.")
        }
        // One locked read-modify-write against the stored value.  The Mac
        // panel and Settings edit the same value, so a copy loaded earlier
        // would undo their changes when saved.
        let current = CleanerExclusions.update { current in
            if let catId = req.toggleCategory, let cat = CleanCategory(rawValue: catId) {
                current.toggleCategory(cat)
            }
            if let path = req.addPath, !path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                current.addPath(path)
            }
            if let path = req.removePath {
                current.removePath(path)
            }
        }
        DispatchQueue.main.async { [weak self] in
            self?.publishCompanion()
        }
        let resp = CompanionExclusionsUpdateResponse(
            status: "ok",
            excludedCategories: Array(current.excludedCategories),
            excludedPaths: Array(current.excludedPaths).sorted(),
            message: "Exclusions updated."
        )
        let data = (try? JSONEncoder().encode(resp)) ?? Data("{}".utf8)
        return (200, data)
    }

    /// A view change the Mac will not take, answered the way the settings
    /// route answers one: the reason, in words the phone can show.
    private static func rejectedViewUpdate(_ message: String) -> (status: Int, body: Data) {
        let resp = CompanionViewUpdateResponse(
            status: "rejected",
            window: "",
            grouping: "",
            cpuScale: "",
            message: nil,
            error: message
        )
        return (400, (try? JSONEncoder().encode(resp)) ?? Data())
    }

    func performRemoteViewUpdate(_ req: CompanionViewUpdateRequest) -> (status: Int, body: Data) {
        // A name the Mac does not recognise is refused rather than ignored,
        // like the sort below.  A phone that was told "ok" would show its
        // own choice while the Mac kept a different one, which is the
        // disagreement this route exists to remove.
        if let raw = req.window, CompanionViewState.window(from: raw) == nil {
            return Self.rejectedViewUpdate("The window must be Now, Past Hour, or Past 24 Hours.")
        }
        if let raw = req.grouping, CompanionViewState.grouping(from: raw) == nil {
            return Self.rejectedViewUpdate("The grouping must be Apps or Processes.")
        }
        if let raw = req.cpuScale, CpuScale.fromPhone(raw) == nil {
            return Self.rejectedViewUpdate("The CPU scale must be Per Core or Share of Machine.")
        }
        let targetWindow = req.window.flatMap { CompanionViewState.window(from: $0) }
        let targetGrouping = req.grouping.flatMap { CompanionViewState.grouping(from: $0) }
        let targetCpuScale = req.cpuScale.flatMap { CpuScale.fromPhone($0) }

        // A sort the Mac does not recognise is refused rather than ignored.
        // A phone that was told "ok" would show its own sort while the Mac
        // kept a different one, which is the disagreement this route exists
        // to remove.
        var targetSort: HogSort?
        if let raw = req.sort {
            guard let parsed = HogSort.fromPhone(raw) else {
                return Self.rejectedViewUpdate("The sort must be CPU or Memory.")
            }
            targetSort = parsed
        }
        let targetSortAscending: Bool? = req.sortAscending

        // The state the Mac is in after the change.  A field the request
        // leaves out keeps the value the Mac has, so the reply describes the
        // Mac's own state instead of a default the Mac never had.  The
        // resolved state is written back under the same lock, so a second
        // request sees the first one's pending change.
        let resolved = viewStateMirror.withLock { current -> CompanionViewState in
            let next = current.resolving(after: req)
            current = next
            return next
        }

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let targetWindow { self.window = targetWindow }
            if let targetGrouping { self.grouping = targetGrouping }
            if let targetCpuScale { self.cpuScale = targetCpuScale }
            if let targetSort { self.sort = targetSort }
            if let targetSortAscending { self.sortAscending = targetSortAscending }
            self.publishCompanion()
        }

        let resp = CompanionViewUpdateResponse(
            status: "ok",
            window: resolved.window.rawValue,
            grouping: resolved.grouping.rawValue,
            cpuScale: resolved.cpuScale.rawValue,
            sort: resolved.sort.rawValue,
            sortAscending: resolved.sortAscending,
            message: "View updated."
        )
        let data = (try? JSONEncoder().encode(resp)) ?? Data("{}".utf8)
        return (200, data)
    }

    /// Checks a settings change from the phone and hands it to the main actor.
    /// Runs on the server queue: it reads no main-actor state.
    nonisolated func performRemoteSettings(_ req: CompanionSettingsUpdateRequest) -> (status: Int, body: Data) {
        let encoder = JSONEncoder()
        switch CompanionSettingsValidator.validate(req) {
        case .failure(let rejection):
            return (400, (try? encoder.encode(CompanionSettingsUpdateResponse.rejected(rejection.message))) ?? Data())
        case .success(let validated):
            if validated.testWebhook {
                guard webhookConfiguredMirror.value else {
                    let none = CompanionSettingsUpdateResponse.rejected("No webhook is set.\u{00A0} Add one first.")
                    return (400, (try? encoder.encode(none)) ?? Data())
                }
                let now = Date()
                let allowed = lastWebhookTestAt.withLock { last -> Bool in
                    guard now.timeIntervalSince(last) >= Self.webhookTestCooldown else { return false }
                    last = now
                    return true
                }
                guard allowed else {
                    let wait = CompanionSettingsUpdateResponse.rejected("A test message was just sent.\u{00A0} Wait a few seconds, then try again.")
                    return (429, (try? encoder.encode(wait)) ?? Data())
                }
            }
            Task { @MainActor [weak self] in self?.applyRemoteSettings(validated) }
            let message = validated.testWebhook ? "Settings updated.\u{00A0} A test message is on its way." : "Settings updated."
            let ok = CompanionSettingsUpdateResponse(status: "ok", message: message, error: nil)
            return (200, (try? encoder.encode(ok)) ?? Data())
        }
    }

    /// Applies a checked change through the same properties Settings uses, so
    /// persistence, Infisical write-through and the timer restart all happen
    /// the way they do for a change made at the Mac.
    func applyRemoteSettings(_ validated: CompanionSettingsValidator.Validated) {
        if let interval = validated.refreshInterval, interval != refreshInterval { refreshInterval = interval }
        if let enabled = validated.alertsEnabled, enabled != alertsEnabled { alertsEnabled = enabled }
        if let threshold = validated.alertThresholdPercent, threshold != alertThresholdPercent { alertThresholdPercent = threshold }
        if let minutes = validated.alertSustainedMinutes, minutes != alertSustainedMinutes { alertSustainedMinutes = minutes }
        if let webhook = validated.webhookURL, webhook != alertWebhookURL { alertWebhookURL = webhook }
        if let choice = validated.appearance, choice != appearance { appearance = choice }
        if let interval = validated.backgroundRefreshInterval, interval != backgroundRefreshInterval { backgroundRefreshInterval = interval }
        if let mode = validated.menuBarLabelMode, mode != menuBarLabelMode { menuBarLabelMode = mode }
        if let login = validated.launchesAtLogin { setLoginItem(login) }
        if validated.testWebhook { alerts.sendTestWebhook(to: alertWebhookURL) }
        publishCompanion()
    }

    /// Checks a Maintain settings change and applies it on the main actor,
    /// whole or not at all.  The router has already checked the opt-in.
    nonisolated func performRemoteMaintainSettings(_ req: CompanionMaintainSettingsRequest) -> (status: Int, body: Data) {
        let encoder = JSONEncoder()
        switch CompanionMaintainSettingsValidator.validate(req) {
        case .failure(let rejection):
            return (400, (try? encoder.encode(CompanionSettingsUpdateResponse.rejected(rejection.message))) ?? Data())
        case .success(let validated):
            Task { @MainActor [weak self] in self?.applyRemoteMaintainSettings(validated) }
            let ok = CompanionSettingsUpdateResponse(status: "ok", message: "Maintenance settings updated.", error: nil)
            return (200, (try? encoder.encode(ok)) ?? Data())
        }
    }

    /// Applies a checked change through the calls the Mac's Maintenance
    /// settings make, so Infisical write-through and the saved config follow
    /// the way they do for a change made at the Mac.
    func applyRemoteMaintainSettings(_ validated: CompanionMaintainSettingsValidator.Validated) {
        // Thresholds first: saveMaintainConfig refreshes from disk, which would
        // revert a step toggle that is not persisted yet.
        var configChanged = false
        if let gib = validated.lowFreeGiB, gib != maintain.lowFreeGiB {
            maintain.lowFreeGiB = gib
            configChanged = true
        }
        if let cap = validated.pm2LogsCapMB, cap != maintain.pm2LogsCapMB {
            maintain.pm2LogsCapMB = cap
            configChanged = true
        }
        if configChanged { maintain.saveMaintainConfig() }
        if let days = validated.worktreeRetireMinDays, days != maintain.worktreeRetireMinDays {
            maintain.worktreeRetireMinDays = days
            maintain.saveWorktreeRetireMinDays()
        }
        for (id, enabled) in validated.stepEnabled.sorted(by: { $0.key < $1.key }) where maintain.isStepEnabled(id) != enabled {
            maintain.setStepEnabled(id, enabled: enabled)
        }
        publishCompanion()
    }

    /// Checks a cleaner settings change and applies it on the main actor.
    /// The router has already checked the cleaner opt-in.
    nonisolated func performRemoteCleanSettings(_ req: CompanionCleanSettingsRequest) -> (status: Int, body: Data) {
        let encoder = JSONEncoder()
        switch CompanionCleanSettingsValidator.validate(req) {
        case .failure(let rejection):
            return (400, (try? encoder.encode(CompanionSettingsUpdateResponse.rejected(rejection.message))) ?? Data())
        case .success(let validated):
            Task { @MainActor [weak self] in self?.applyRemoteCleanSettings(validated) }
            let ok = CompanionSettingsUpdateResponse(status: "ok", message: "Cleaner settings updated.", error: nil)
            return (200, (try? encoder.encode(ok)) ?? Data())
        }
    }

    func applyRemoteCleanSettings(_ validated: CompanionCleanSettingsValidator.Validated) {
        if validated.tempFileMinimumHours != remoteTempPolicy().minimumUntouchedHours {
            remoteTempPolicySaver(validated.tempFileMinimumHours)
        }
        publishCompanion()
    }

    /// Runs Sample for 3 Seconds on the first live member of the row the phone
    /// chose and answers with the report's name and busiest call sites.  The
    /// report is written where the Mac's own sample writes it, and no window
    /// opens on the Mac.
    nonisolated func performRemoteSample(target: CompanionTarget, completion: @escaping @Sendable (CompanionServer.Reply) -> Void) {
        func reply(_ status: Int, _ response: CompanionSampleResponse) -> CompanionServer.Reply {
            (status, (try? JSONEncoder().encode(response)) ?? Data())
        }
        // One sample at a time.  Every path below ends in `completion`, and
        // `finish` clears the flag before it is called.
        let inFlight = sampleInFlight
        let started = inFlight.withLock { busy -> Bool in
            if busy { return false }
            busy = true
            return true
        }
        guard started else {
            completion(reply(409, CompanionSampleResponse(status: "busy", name: target.name, error: "A sample is already running on this Mac.\u{00A0} Wait for it to finish.")))
            return
        }
        let finish: @Sendable (CompanionServer.Reply) -> Void = { result in
            inFlight.value = false
            completion(result)
        }
        switch ProcessControl.sampleChoice(members: target.members, fallbackName: target.name) {
        case .changed(let name):
            finish(reply(400, CompanionSampleResponse(status: "changed", name: name, error: CompanionTargets.unresolvedMessage(for: CompanionProcessRequest(rowId: target.rowId, pid: nil)))))
        case .blocked(let name, let reason):
            finish(reply(400, CompanionSampleResponse(status: "blocked", name: name, error: "\(name) is \(reason).\u{00A0} Hog Hunter will not sample it.")))
        case .ready(let key, let name):
            SampleReport.run(name: name, pid: key.pid) { outcome in
                switch outcome {
                case .failed(let message):
                    finish(reply(400, CompanionSampleResponse(status: "failed", name: name, error: message)))
                case .written(let url):
                    DispatchQueue.global(qos: .utility).async {
                        let summary = SampleReport.summary(of: SampleReport.tailText(of: url))
                        finish(reply(200, CompanionSampleResponse(
                            status: "ok",
                            name: name,
                            message: "Sampled \(name) for 3 seconds.\u{00A0} The report is on the Mac in Logs/HogHunter.",
                            fileName: url.lastPathComponent,
                            bytes: SampleReport.byteCount(of: url),
                            summary: summary
                        )))
                    }
                }
            }
        }
    }

    /// Tames or restores every live process behind the row the phone chose.
    /// Each member is checked against the live process table first, so a pid
    /// that now belongs to something else is left alone.
    nonisolated func performRemoteTame(target: CompanionTarget, action: String) -> (status: Int, body: Data) {
        // Whitelist: only "tame" and "untame" may act.  Any other spelling
        // must not silently fall through to untame (restoring priority).
        let normalized = action.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalized == "tame" || normalized == "untame" else {
            let response = CompanionTameResponse(
                status: "rejected", pid: target.members.first?.pid ?? 0, name: target.name,
                isTamed: false, message: nil,
                error: "The tame action must be tame or untame.", acted: 0, skipped: target.members.count
            )
            return (400, (try? JSONEncoder().encode(response)) ?? Data())
        }
        let isTame = normalized == "tame"
        let outcome = isTame
            ? ProcessControl.tame(
                members: target.members, fallbackName: target.name,
                strength: ActivityFocusSettings.load(from: defaults).tameStrength
            )
            : ProcessControl.untame(members: target.members, fallbackName: target.name)
        let acted = outcome.actedOn
        let skipped = outcome.results.count - acted
        // The row reads as tamed only if every member we may touch is.
        let tameable = outcome.results.filter {
            if case .changed = $0.outcome { return false }
            if case .blocked = $0.outcome { return false }
            return true
        }
        let isNowTamed = !tameable.isEmpty && tameable.allSatisfy { ProcessControl.isTamed($0.key) }
        let verb = isTame ? "tamed" : "restored"
        let response = CompanionTameResponse(
            status: acted > 0 ? "ok" : Self.failureStatus(outcome),
            pid: target.members.first?.pid ?? 0,
            name: target.name,
            isTamed: isNowTamed,
            message: acted > 0 ? (outcome.message ?? "\(target.name) \(verb).") : nil,
            error: acted > 0 ? nil : outcome.message,
            acted: acted,
            skipped: skipped
        )
        let data = (try? JSONEncoder().encode(response)) ?? Data()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            Task { @MainActor [weak self] in self?.tick() }
        }
        // 400, not 200, when nothing happened: the phone must not show
        // "Priority Updated" for a blocked or failed request.
        return (acted > 0 ? 200 : 400, data)
    }

    /// `changed`, `blocked`, or `failed`, from what stopped a request that acted on nothing.
    nonisolated static func failureStatus(_ outcome: ProcessControl.QuitOutcome) -> String {
        for result in outcome.results {
            switch result.outcome {
            case .changed: return "changed"
            case .blocked: return "blocked"
            case .failed, .partial: return "failed"
            case .asked, .forced: continue
            }
        }
        return "changed"
    }

    /// Quits, or force quits, every live process behind the row the phone
    /// chose, each after a live identity check.
    nonisolated func performRemoteQuit(target: CompanionTarget, force: Bool) -> (status: Int, body: Data) {
        let outcome = ProcessControl.quit(members: target.members, fallbackName: target.name, force: force)
        let acted = outcome.actedOn
        let skipped = outcome.results.count - acted
        let sent = force ? "Force quit signal sent to" : "Quit signal sent to"
        let response = CompanionQuitResponse(
            status: acted > 0 ? (force ? "forced" : "asked") : Self.failureStatus(outcome),
            pid: target.members.first?.pid ?? 0,
            name: target.name,
            message: acted > 0 ? (outcome.message ?? "\(sent) \(target.name).") : nil,
            error: acted > 0 ? nil : outcome.message,
            acted: acted,
            skipped: skipped
        )
        guard let data = try? CompanionJSON.encoder().encode(response) else {
            return (500, Data("{\"error\": \"Failed to encode response\"}".utf8))
        }
        return (acted > 0 ? 200 : 400, data)
    }

    /// Starts a phone-requested clean and calls `completion` once, when it
    /// has finished.  It returns at once: the server queue also answers the
    /// phone's snapshot polls, and a clean can run for minutes.  Progress
    /// reaches the phone through the snapshot's `cleanProgress`.
    nonisolated private func performRemoteClean(request: CompanionCleanRequest?, completion: @escaping @Sendable (CompanionServer.Reply) -> Void) {
        Task { @MainActor [weak self] in
            guard let self else {
                completion((500, Data("{\"error\": \"Store unavailable\"}".utf8)))
                return
            }
            completion(await self.runRemoteClean(request: request))
        }
    }

    /// The reply that refuses a phone's clean request, or nil to go ahead.
    /// One clean at a time, whoever started it.
    nonisolated static func cleanRefusal(remoteInFlight: Bool, macIsCleaning: Bool) -> CompanionServer.Reply? {
        guard remoteInFlight || macIsCleaning else { return nil }
        let body = #"{"status":"busy","error":"A clean is already running on this Mac.\u00a0 Watch its progress in the app."}"#
        return (409, Data(body.utf8))
    }

    /// The scan a clean request may use: the one the Mac holds, if it is ready.
    private var readyRemoteScan: RemoteCleanScan? {
        if case .ready(let scan) = remoteScanState { return scan }
        return nil
    }

    /// Internal, not private, so tests can drive a whole clean without a socket.
    @MainActor
    func runRemoteClean(request: CompanionCleanRequest?) async -> CompanionServer.Reply {
        invalidateRemoteScanIfTempPolicyChanged()
        if let refusal = Self.cleanRefusal(remoteInFlight: remoteCleanInFlight, macIsCleaning: activeCleanProgress?.isCleaning == true) {
            return refusal
        }

        // Everything that can refuse the request happens before the first
        // await, so two requests cannot both get past these checks.
        let tier: CleanTier
        var itemsToClean: [CleanItem] = []
        let needsScan: Bool
        if let request {
            switch CompanionCleanerReport.plan(for: request, scan: readyRemoteScan) {
            case .failure(let refusal):
                return refusal.reply
            case .success(let plan):
                tier = plan.tier
                itemsToClean = plan.items
            }
            // The scan is spent when the clean has removed something (below),
            // not before: one that stops early (the safety snapshot failed, the
            // connection dropped) touched nothing, and its scan still stands.
            // Meanwhile `remoteCleanInFlight` refuses a second clean.
            needsScan = false
        } else {
            // An older phone: the Standard clean with the Mac's default selection.
            tier = .standard
            needsScan = true
        }
        remoteCleanInFlight = true
        defer { remoteCleanInFlight = false }

        let runId = UUID()
        let cleaner = remoteCleanerFactory()
        let exclusions = remoteExclusions()

        activeCleanRunId = runId
        if needsScan {
            activeCleanProgress = CompanionCleanProgress(
                isCleaning: true,
                phase: "scanning",
                progress: 0.05,
                statusText: "Scanning Mac clutter…",
                currentItem: nil,
                itemsCleaned: 0,
                totalItems: 0,
                bytesReclaimed: 0,
                formattedBytesReclaimed: "0 B",
                snapshotName: nil,
                error: nil
            )
            publishCompanion()
            let scanReport = await remoteScanner(tier, exclusions, .quick) { _ in }
            itemsToClean = CompanionCleanerReport.defaultSelection(of: scanReport)
        }
        let totalItems = max(1, itemsToClean.count)

        activeCleanRunId = runId
        activeCleanProgress = CompanionCleanProgress(
            isCleaning: true,
            phase: "snapshot",
            progress: 0.15,
            statusText: "Saving a safety copy…",
            currentItem: nil,
            itemsCleaned: 0,
            totalItems: totalItems,
            bytesReclaimed: 0,
            formattedBytesReclaimed: "0 B",
            snapshotName: nil,
            error: nil
        )
        publishCompanion()

        let cleanResult = await cleaner.clean(
            items: itemsToClean,
            tier: tier,
            createSnapshot: true,
            exclusions: exclusions,
            progress: makeRemoteCleanReporter(runId: runId, totalItems: totalItems)
        )

        // What the scan listed is gone or changing once a clean has removed
        // something, so the next clean needs a new scan.
        if request != nil, cleanResult.itemsRemoved > 0 {
            discardRemoteScan()
        }

        // The Mac's cleaner writes a row for every clean that removed
        // something; a clean the phone starts is no different.
        if let record = CleanupHistoryRecord.record(from: cleanResult, source: "iPhone") {
            cleanupHistory.append(record)
        }

        let responseObj = CompanionCleanResponse(
            status: "completed",
            bytesReclaimed: cleanResult.bytesReclaimed,
            formattedBytesReclaimed: cleanResult.formattedBytesReclaimed,
            itemsRemoved: cleanResult.itemsRemoved,
            snapshotCreated: cleanResult.snapshotName != nil,
            snapshotName: cleanResult.snapshotName,
            tier: cleanResult.tier.title,
            observedFreeBytesChange: cleanResult.observedFreeBytesChange
        )
        let resultData = (try? JSONEncoder().encode(responseObj)) ?? Data("{}".utf8)

        activeCleanRunId = runId
        activeCleanProgress = CompanionCleanProgress(
            isCleaning: false,
            phase: "completed",
            progress: 1.0,
            statusText: "Estimated moved/removed: \(cleanResult.formattedBytesReclaimed)",
            currentItem: nil,
            itemsCleaned: cleanResult.itemsRemoved,
            totalItems: totalItems,
            bytesReclaimed: cleanResult.bytesReclaimed,
            formattedBytesReclaimed: cleanResult.formattedBytesReclaimed,
            snapshotName: cleanResult.snapshotName,
            // The phone gets a count, never the raw paths: a safety check can
            // name the absolute path it refused to delete.
            error: cleanResult.errors.isEmpty ? nil : "Clean finished with \(cleanResult.errors.count) item\(cleanResult.errors.count == 1 ? "" : "s") that could not be removed.\u{00A0} Details are on the Mac.",
            observedFreeBytesChange: cleanResult.observedFreeBytesChange
        )
        publishCompanion()

        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            guard let self else { return }
            // Only clear the run that scheduled this timer.
            if self.activeCleanRunId == runId {
                self.activeCleanProgress = nil
                self.activeCleanRunId = nil
                self.publishCompanion()
            }
        }
        return (200, resultData)
    }

    // MARK: - The phone's cleaner: scan and report

    /// Starts a scan for the phone.  Answers at once; the scan runs on a
    /// utility task and the phone reads its progress from the report.  One
    /// scan at a time, and none while a clean is running.
    @MainActor
    func beginRemoteCleanScan(_ request: CompanionCleanScanRequest) -> CompanionServer.Reply {
        invalidateRemoteScanIfTempPolicyChanged()
        let tier: CleanTier
        switch CompanionCleanerReport.validate(request) {
        case .failure(let refusal): return refusal.reply
        case .success(let parsed): tier = parsed
        }
        if let refusal = Self.cleanRefusal(remoteInFlight: remoteCleanInFlight, macIsCleaning: activeCleanProgress?.isCleaning == true) {
            return refusal
        }
        if case .scanning = remoteScanState {
            // A scan that never finishes (a folder that will not answer) must
            // not shut the cleaner for good.
            if let started = remoteScanStartedAt, Date().timeIntervalSince(started) > remoteScanWatchdog {
                discardRemoteScan()
            } else {
                let body = #"{"status":"busy","error":"A scan is already running on this Mac.\u00a0 Watch its progress in the app."}"#
                return (409, Data(body.utf8))
            }
        }
        let id = UUID().uuidString
        remoteScanTempPolicy = remoteTempPolicy()
        remoteScanTempPolicyRevision = TempFileSafetyPolicy.currentRevision
        remoteScanState = .scanning(id: id, tier: tier, category: "Starting \(tier.title) scan…")
        remoteScanTask?.cancel()
        // The same call the Mac's own cleaner makes, so the phone previews
        // exactly what the Mac would find.
        let scanner = remoteScanner
        let exclusions = remoteExclusions()
        remoteScanStartedAt = Date()
        remoteScanTask = Task.detached(priority: .utility) { [weak self] in
            let report = await scanner(tier, exclusions, request.depth == "deeper" ? .deeper : .quick) { category in
                Task { @MainActor [weak self] in self?.noteRemoteScanProgress(id: id, category: category) }
            }
            guard !Task.isCancelled else { return }
            let scan = CompanionCleanerReport.build(from: report, id: id, depth: request.depth)
            await MainActor.run { [weak self] in self?.finishRemoteScan(scan) }
        }
        let response = CompanionCleanScanResponse(status: "scanning", scanId: id, tier: tier.rawValue, message: "Scanning \(tier.title).")
        return (202, (try? JSONEncoder().encode(response)) ?? Data())
    }

    /// Forgets the scan, running or finished.  A scan lists paths on this Mac,
    /// so it goes when sharing or the cleaner opt-in does.
    @MainActor
    func discardRemoteScan() {
        remoteScanTask?.cancel()
        remoteScanTask = nil
        remoteScanStartedAt = nil
        remoteScanTempPolicy = nil
        remoteScanTempPolicyRevision = nil
        remoteScanState = .idle
    }

    /// Only scan state is discarded.  An active clean keeps its task, busy
    /// flag, progress, and snapshot/exclusion safeguards until it finishes.
    @MainActor
    private func invalidateRemoteScanIfTempPolicyChanged() {
        guard let policy = remoteScanTempPolicy, let revision = remoteScanTempPolicyRevision else { return }
        if policy != remoteTempPolicy() || revision != TempFileSafetyPolicy.currentRevision {
            discardRemoteScan()
        }
    }

    @MainActor
    private func noteRemoteScanProgress(id: String, category: String) {
        invalidateRemoteScanIfTempPolicyChanged()
        guard case .scanning(let current, let tier, _) = remoteScanState, current == id else { return }
        remoteScanState = .scanning(id: id, tier: tier, category: category)
    }

    @MainActor
    private func finishRemoteScan(_ scan: RemoteCleanScan) {
        invalidateRemoteScanIfTempPolicyChanged()
        guard case .scanning(let current, _, _) = remoteScanState, current == scan.id else { return }
        remoteScanState = .ready(scan)
    }

    /// The cleaner's state for the phone: nothing, a scan under way, or a
    /// finished scan with its items, plus the recent cleanup history.
    @MainActor
    func remoteCleanReportReply(now: Date = Date()) -> CompanionServer.Reply {
        invalidateRemoteScanIfTempPolicyChanged()
        if case .ready(let scan) = remoteScanState, now.timeIntervalSince(scan.scannedAt) > CompanionCleanerReport.scanLifetime {
            remoteScanState = .idle
        }
        var report = CompanionCleanReport(state: "idle")
        switch remoteScanState {
        case .idle:
            break
        case .scanning(let id, let tier, let category):
            report.state = "scanning"
            report.scanId = id
            report.tier = tier.rawValue
            report.scanningCategory = category
        case .ready(let scan):
            report.state = "ready"
            report.scanId = scan.id
            report.tier = scan.tier.rawValue
            report.scannedAt = scan.scannedAt
            report.totalBytes = scan.totalBytes
            report.totalText = (scan.isPartial ? "at least " : "") + HogFormat.memory(scan.totalBytes)
            report.isPartial = scan.isPartial
            report.incompleteCategories = scan.incompleteCategories
            report.scanDepth = scan.scanDepth
            report.totalItems = scan.totalItems
            report.categories = scan.categories
        }
        report.history = cleanupHistory.recentRecords(limit: 10).map(CompanionCleanerReport.record)
        guard let data = try? CompanionJSON.encoder().encode(report) else {
            return (500, Data("{\"error\": \"Failed to encode the report\"}".utf8))
        }
        return (200, data)
    }

    /// Builds the progress callback outside the main actor, so the cleaner can
    /// call it from its own thread.  Throttled to a few updates a second.
    nonisolated private func makeRemoteCleanReporter(runId: UUID, totalItems: Int) -> (Double, String) -> Void {
        var lastReportedTime = Date.distantPast
        var lastReportedFraction: Double = -1.0
        return { [weak self] fraction, itemTitle in
            let now = Date()
            let isMilestone = DiskCleaner.isSnapshotProgress(itemTitle) || fraction >= 1.0 || (fraction - lastReportedFraction) >= 0.05 || now.timeIntervalSince(lastReportedTime) >= 0.25
            guard isMilestone else { return }
            lastReportedFraction = fraction
            lastReportedTime = now
            let scaled = 0.15 + (fraction * 0.8)
            let itemsCleaned = Int(fraction * Double(totalItems))
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.activeCleanRunId = runId
                self.activeCleanProgress = CompanionCleanProgress(
                    isCleaning: true,
                    phase: DiskCleaner.isSnapshotProgress(itemTitle) ? "snapshot" : (fraction >= 1.0 ? "finishing" : "cleaning"),
                    progress: scaled,
                    statusText: DiskCleaner.isSnapshotProgress(itemTitle) ? itemTitle : "Cleaning \(itemTitle)…",
                    currentItem: itemTitle,
                    itemsCleaned: itemsCleaned,
                    totalItems: totalItems,
                    bytesReclaimed: 0,
                    formattedBytesReclaimed: "…",
                    snapshotName: nil,
                    error: nil
                )
                self.publishCompanion()
            }
        }
    }

    // MARK: - iPhone companion

    func refreshPairedDevices() {
        pairedDevices = companionDevices.devices
    }

    /// Cuts off one phone.  Its token stops working at once; it falls back to
    /// the pairing screen the next time it asks.
    func revokeCompanionDevice(id: String) {
        companionDevices.revoke(id: id)
        refreshPairedDevices()
    }

    func revokeAllCompanionDevices() {
        companionDevices.revokeAll()
        refreshPairedDevices()
    }

    func regenerateCompanionCode() {
        companionCode = CompanionToken.make()
        defaults.set(companionCode, forKey: Key.companionCode)
        companionServer.updateToken(companionCode)
    }

    private var companionDisplayName: String {
        let name = Host.current().localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let name, !name.isEmpty { return name }
        return "This Mac"
    }

    var companionPort: UInt16 { companionServer.activePort }

    private func syncCompanion() {
        guard shareWithIPhone else {
            companionServer.stop()
            companionStatus = "Off"
            companionTopAppsRefreshTask?.cancel()
            companionTopAppsRefreshTask = nil
            CompanionNetworkCache.shared.reset()
            // A scan lists paths on this Mac, so it goes when sharing does.
            discardRemoteScan()
            return
        }
        companionStatus = "Starting"
        let name = companionDisplayName
        companionServer.start(name: name, peerID: companionPeerID, token: companionCode) { [weak self] status in
            Task { @MainActor in
                self?.companionStatus = status
            }
        }
        refreshHistory()
        publishCompanion()
        // The phone's app-storage list is not walked here.  The first snapshot
        // a phone fetches starts that (HH-305), so sharing with no phone
        // reading costs nothing.
        startCompanionTopAppsTimer()
    }

    /// Keeps the phone's "Mac Storage by App" section current while a phone is
    /// reading: every five minutes it asks the builder for a refresh, and the
    /// builder walks only when its list is stale and a phone fetched a
    /// snapshot in the last two minutes.  With Share With iPhone on and no
    /// phone reading, this starts nothing (HH-305).
    private func startCompanionTopAppsTimer() {
        companionTopAppsRefreshTask?.cancel()
        companionTopAppsRefreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5 * 60 * 1_000_000_000)
                if Task.isCancelled { return }
                guard let self, self.shareWithIPhone else { return }
                if CompanionSnapshotBuilder.topAppsWantsWalk() {
                    CompanionSnapshotBuilder.refreshTopApps(runningBundleIds: self.runningBundleIdsSnapshot())
                }
            }
        }
    }

    private var companionTopAppsRefreshTask: Task<Void, Never>?

    /// Reads the Maintain's files when the copy in memory is more than
    /// 30 seconds old.  Called on the server queue each time a phone fetches a
    /// snapshot, so the files are read only while someone is looking.
    nonisolated private func refreshCompanionMaintainIfStale() {
        Task { @MainActor [weak self] in self?.maintain.refreshIfStale(maxAge: 30) }
    }

    /// Asks the drive store for a fresh probe when its copy is stale.  Called
    /// on the server queue each time a phone fetches a snapshot, so the
    /// phone's drives section stays fresh even when the Mac's panel is closed
    /// and its refresh loop is not running.  The store throttles probes to
    /// one a minute; a probe that changed nothing publishes nothing.
    nonisolated private func refreshCompanionDrivesIfStale() {
        Task { @MainActor [weak self] in
            let before = MountedDriveStore.shared.rows
            await MountedDriveStore.shared.refresh()
            guard let self, MountedDriveStore.shared.rows != before else { return }
            self.publishCompanion()
        }
    }

    /// Starts a full Maintain run and answers at once.  Runs on the
    /// server queue; the run itself proceeds on the main actor and the phone
    /// watches the snapshot.  The router has already checked the opt-in and
    /// that no run is going.
    nonisolated func performRemoteMaintainRun(kind: String) -> CompanionServer.Reply {
        // The router checks this too.  The store runs whatever it is handed, so
        // the last line before the script re-checks it.
        guard CompanionService.maintainRunKinds.contains(kind) else {
            return (400, Data(#"{"status":"rejected","error":"That kind of run is not available from iPhone."}"#.utf8))
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.maintain.runNow(kind)
            // The router set its flag when it accepted the request.  Bring it
            // back in line with the store whatever happened: if the Mac
            // panel's own run got there first, the store is already running.
            self.companionServer.maintainRunning = self.maintain.isRunningNow
        }
        let body: [String: String] = [
            "status": "started",
            "message": "A full maintenance run has started on this Mac.\u{00A0} It can take several minutes.\u{00A0} Watch its progress in the app.",
        ]
        return (202, (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }

    /// The Maintain part of the phone snapshot.  Step detail can name
    /// lane folders and servers, and the snapshot is readable with the shared
    /// code from anywhere, so the steps travel only when the owner allowed
    /// the phone to run the maintain.
    func maintainStatusForPhone(detailed: Bool = false, now: Date = Date()) -> CompanionMaintainStatus? {
        let includeDetails = detailed && allowRemoteMaintain
        var status = CompanionMaintain.status(
            from: maintain.status,
            history: maintain.history,
            isRunning: maintain.isRunningNow,
            includeSteps: includeDetails,
            now: now,
            settings: includeDetails ? maintainSettingsForPhone() : nil
        )
        if includeDetails {
            status?.automaticCleanup = CompanionSnapshotBuilder.automaticCleanup(
                regimen: CleanRegimen.load().sanitized(), runner: cleanRegimen, now: now
            )
        }
        return status
    }

    /// The steps, thresholds and custom script names the phone may see and
    /// change, under the same opt-in as the step detail.
    private func maintainSettingsForPhone() -> CompanionMaintain.Settings {
        CompanionMaintain.Settings(
            stepSettings: CompanionMaintain.stepSettings(visible: maintain.visibleCatalog, isEnabled: { maintain.isStepEnabled($0) }),
            tuning: CompanionMaintainTuning(
                lowFreeGiB: maintain.lowFreeGiB,
                worktreeRetireMinDays: maintain.worktreeRetireMinDays,
                pm2LogsCapMB: maintain.pm2LogsCapMB
            ),
            customScripts: CompanionMaintain.scripts(maintain.customScripts, isEnabled: { maintain.isStepEnabled($0) })
        )
    }

    /// Keeps the router's "a run is going" flag current and the phone's
    /// snapshot fresh as the shared store changes.
    private func observeMaintain() {
        let server = companionServer
        // `@Published` publishes before it stores, so the value handed to the
        // sink is the new one while the property still holds the old one.
        maintain.$isRunningNow
            .removeDuplicates()
            .sink { running in server.maintainRunning = running }
            .store(in: &maintainObservers)
        // Publishing reads the properties themselves, so it hops to the main
        // actor's next turn, after the change has landed.
        maintain.$isRunningNow
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishCompanion() } }
            .store(in: &maintainObservers)
        maintain.$status
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishCompanion() } }
            .store(in: &maintainObservers)
        // A step, threshold or script change reaches a phone allowed to see
        // them when it lands, whoever made it.
        maintain.$stepToggles
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishMaintainSettingsChange() } }
            .store(in: &maintainObservers)
        maintain.$lowFreeGiB
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishMaintainSettingsChange() } }
            .store(in: &maintainObservers)
        maintain.$pm2LogsCapMB
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishMaintainSettingsChange() } }
            .store(in: &maintainObservers)
        maintain.$worktreeRetireMinDays
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishMaintainSettingsChange() } }
            .store(in: &maintainObservers)
        maintain.$customScripts
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishMaintainSettingsChange() } }
            .store(in: &maintainObservers)
        // A new server reading reaches the phone when it arrives, not at the
        // next sample, and only matters to a phone allowed to see it.
        maintain.vpsStore.$snapshot
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishServerChange() } }
            .store(in: &maintainObservers)
        maintain.vpsStore.$lastReadError
            .dropFirst()
            .removeDuplicates()
            .sink { [weak self] _ in Task { @MainActor [weak self] in self?.publishServerChange() } }
            .store(in: &maintainObservers)
    }

    /// Asks the network cache for a fresh scan when its copy is stale.  Called
    /// on the server queue each time a phone fetches a snapshot, so `lsof`
    /// runs only while someone is looking at the Network tab's data.
    nonisolated private func refreshCompanionNetworkIfStale() {
        CompanionNetworkCache.shared.refreshIfStale(completion: { [weak self] in
            Task { @MainActor [weak self] in self?.publishCompanion() }
        })
    }

    /// Asks for a fresh app-storage list for the phone's "Mac Storage by App"
    /// section.  Called on the server queue each time a phone fetches a
    /// snapshot.  The builder walks only when its list is stale and a phone
    /// is reading (HH-305), and the running bundle ids are read on the main
    /// actor only when a walk will start, so this hops there, usually does
    /// nothing, and returns at once.
    nonisolated private func refreshCompanionTopAppsIfStale() {
        Task { @MainActor [weak self] in
            guard let self, CompanionSnapshotBuilder.topAppsWantsWalk() else { return }
            CompanionSnapshotBuilder.refreshTopApps(runningBundleIds: self.runningBundleIdsSnapshot())
        }
    }

    private func publishMaintainSettingsChange() {
        if allowRemoteMaintain { publishCompanion() }
    }

    private func publishServerChange() {
        publishHostWidgets()
        if allowRemoteServerStatus { publishCompanion() }
    }

    /// Reuse the existing in-memory sampler and VPS status. No extra Linux
    /// login, network probe, process list, or hostname enters widget storage.
    private func publishHostWidgets(now: Date = Date()) {
        guard started, ApplicationRunMode.current.allowsLiveProbes else { return }
        let localDate = pulse.sampledAt == .distantPast ? nil : pulse.sampledAt
        var hosts = [CloudWidgetHost(
            id: CloudWidgetHost.macRole, name: "This Mac", sampledAt: localDate,
            cpu: hasBaseline ? CloudWidgetHost.percentage(pulse.cpuPercent) : nil,
            memory: localDate == nil ? nil : CloudWidgetHost.percentage(pulse.memoryPercent),
            disk: CloudWidgetHost.percentage(diskSpace.map { $0.usedFraction * 100 }),
            state: localDate == nil ? .waiting : .current)]
        let vps = maintain.vpsStore
        if !vps.configuredHost.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let reading = vps.snapshot
            let sample = reading?.generatedAtDate
            let state: CloudWidgetHost.State
            if vps.lastReadError != nil { state = .offline }
            else if reading == nil { state = .waiting }
            else if CompanionServerStatus.readingState(generatedAt: sample, now: now) == .ok { state = .current }
            else { state = .stale }
            let memory = reading?.memory.flatMap { $0.totalBytes > 0 ? $0.usedPercentage : nil }
            hosts.append(CloudWidgetHost(id: CloudWidgetHost.serverRole, name: "Server", sampledAt: sample,
                cpu: CloudWidgetHost.percentage(reading?.cpu?.pct), memory: CloudWidgetHost.percentage(memory),
                disk: CloudWidgetHost.percentage(reading?.rootDevice?.usedFraction.map { $0 * 100 }),
                state: state, validUntil: sample?.addingTimeInterval(CompanionServerStatus.staleAfter)))
        }
        CloudResourceStore.shared.setBuiltInHosts(hosts)
    }

    private func publishCompanion() {
        guard shareWithIPhone else { return }
        let snapshots = companionSnapshots()
        // Actions resolve only against rows the phone was actually sent:
        // the active rows plus both authoritative shortlists (HH-255).
        // History rows carry no keys, so they stay unresolvable and read-only.
        let activity = selectedActivity
        var advertised = activity?.rows ?? []
        var seen = Set(advertised.map(\.id))
        for row in (activity?.cpuRows ?? []) + (activity?.memoryRows ?? []) where seen.insert(row.id).inserted {
            advertised.append(row)
        }
        companionServer.update(snapshot: snapshots.plain, detailed: snapshots.detailed, targets: CompanionTargets.index(advertised))
    }

    /// What the phone reads.  `plain` goes to the shared code and to anyone
    /// arriving from outside the local network and Tailscale.  `detailed`, when
    /// there is one, goes only to a phone's own token from the local network or
    /// Tailscale.  Each opt-in adds only its own detail.
    func companionSnapshots(now: Date = Date()) -> (plain: CompanionSnapshot, detailed: CompanionSnapshot?) {
        let sampledAt = pulse.sampledAt == .distantPast ? Date() : pulse.sampledAt
        let networkScan = CompanionNetworkCache.shared.current
        let activity = selectedActivity
        let snapshot = CompanionSnapshotBuilder.make(
            hostName: companionDisplayName,
            sampledAt: sampledAt,
            hasBaseline: hasBaseline,
            window: window,
            grouping: grouping,
            scale: cpuScale,
            pulse: pulse,
            rows: activity?.rows ?? [],
            cpuRows: activity?.cpuRows ?? [],
            memoryRows: activity?.memoryRows ?? [],
            storage: CompanionSnapshotBuilder.currentStorageSummary(
                drives: MountedDriveStore.shared.rows,
                directories: directoryUsage.rows,
                diskSpace: diskSpace
            ),
            network: networkScan.rows,
            networkNote: networkScan.note,
            cleanProgress: activeCleanProgress,
            remoteQuitAllowed: allowRemoteQuit,
            remoteCleanAllowed: allowRemoteClean,
            remoteEditAllowed: allowRemoteEdit,
            bandwidth: CompanionSnapshotBuilder.bandwidth(reading: bandwidth.reading, peaks: bandwidth.peaks, error: bandwidth.lastError),
            cpuHistory: recentCpuPercents,
            settings: CompanionSnapshotBuilder.settingsSummary(
                refreshInterval: refreshInterval,
                alertsEnabled: alertsEnabled,
                alertThresholdPercent: alertThresholdPercent,
                alertSustainedMinutes: alertSustainedMinutes,
                webhookURL: alertWebhookURL,
                webhookStatus: alerts.lastWebhookStatus,
                notificationsDenied: alerts.authorizationDenied,
                appearance: appearance,
                backgroundRefreshInterval: backgroundRefreshInterval,
                menuBarLabelMode: menuBarLabelMode,
                sort: sort,
                sortAscending: sortAscending,
                resolvedAppearance: appearance.resolvedName,
                launchesAtLogin: launchesAtLogin
            ),
            remoteMaintainAllowed: allowRemoteMaintain,
            maintain: maintainStatusForPhone(now: now)
        )
        // The issues are worked out once, with the server's in them, and the
        // plain snapshot keeps only the Mac's.  `lastReadError` rather than
        // `errorMessage`, so a failing server does not read as calm while a
        // retry is running.
        let evaluated = flaggedIssues
        // The plain snapshot is what the shared code reads, and the shared code
        // cannot act, so its issues carry no actions.  Only the detailed one,
        // which goes to a phone's own token on a trusted link, offers them.
        let plainIssues = CompanionServerStatusBuilder.issues(evaluated)
        let actionIssues = CompanionServerStatusBuilder.issues(evaluated, allowed: .init(quit: allowRemoteQuit, clean: allowRemoteClean, refresh: allowRemoteServerStatus))
        let hasActions = actionIssues.contains { $0.action != nil }
        var plain = snapshot
        if plain.storage != nil {
            plain.storage?.tempFileMinimumHours = remoteTempPolicy().minimumUntouchedHours
            if let cleanable = standardCleanableForPhone(now: now) {
                plain.storage?.standardCleanableBytes = cleanable
                plain.storage?.standardCleanableText = HogFormat.memory(cleanable) + " Cleanable"
            }
        }
        plain.remoteServerStatusAllowed = allowRemoteServerStatus
        plain.flaggedIssues = plainIssues.filter { !$0.isServer }
        plain.flaggedIssuesCoverServer = false
        guard allowRemoteMaintain || allowRemoteServerStatus || hasActions else { return (plain, nil) }
        var detailed = plain
        detailed.flaggedIssues = actionIssues.filter { !$0.isServer }
        if allowRemoteMaintain {
            detailed.maintain = maintainStatusForPhone(detailed: true, now: now)
        }
        if allowRemoteServerStatus {
            detailed.server = serverStatusForPhone(now: now)
            detailed.remoteServerControlAllowed = serverControlEffective
            detailed.flaggedIssues = actionIssues
            detailed.flaggedIssuesCoverServer = true
        }
        return (plain, detailed)
    }

    /// What a Standard clean could free, from the scan the Mac holds for the
    /// phone.  Nil when no Standard scan is held or it is too old to trust.
    /// A scan runs only when someone asks for one, so this never starts one.
    private func standardCleanableForPhone(now: Date) -> UInt64? {
        guard let scan = readyRemoteScan, scan.tier == .standard,
              now.timeIntervalSince(scan.scannedAt) < CompanionCleanerReport.scanLifetime else { return nil }
        return scan.totalBytes
    }

    /// The server block, built only for the detailed snapshot.
    private func serverStatusForPhone(now: Date) -> CompanionServerStatus {
        let vps = maintain.vpsStore
        let key = CompanionServerStatusMemo.Key(
            host: vps.configuredHost,
            snapshot: vps.snapshot,
            error: vps.lastReadError,
            fetchedAt: vps.lastFetchDate,
            readingState: CompanionServerStatus.readingState(generatedAt: vps.snapshot?.generatedAtDate, now: now),
            cpuScale: cpuScale,
            maintenanceTargetID: vps.maintenanceTargetID
        )
        return serverStatusMemo.status(for: key) {
            CompanionServerStatusBuilder.make(
                configuredHost: vps.configuredHost,
                snapshot: vps.snapshot,
                error: vps.lastReadError,
                fetchedAt: vps.lastFetchDate,
                cpuHistory: vps.cpuHistory.buckets.map(\.average),
                databaseChange: { vps.databasePercentChange(key: $0) },
                directoryChange: { vps.directoryPercentChange(path: $0) },
                cpuScale: cpuScale,
                maintenanceTargetID: vps.maintenanceTargetID,
                now: now
            )
        }
    }

    // MARK: - Staleness

    /// Called by the panel's timer-free redraws; cheap enough to run often.
    func refreshStaleness(now: Date = Date()) {
        isStale = pulse.sampledAt != .distantPast
            && now.timeIntervalSince(pulse.sampledAt) > 3 * effectiveRefreshInterval
    }
}
