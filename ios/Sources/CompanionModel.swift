import Foundation
import Network
import Observation
#if canImport(UIKit)
import UIKit
#endif
import WidgetKit

struct SavedMac: Codable, Equatable {
    var peerID: String
    var name: String
    var token: String
    var remoteHost: String? = nil
    var remotePort: Int? = nil
    var useTLS: Bool? = nil
}

struct DiscoveredMac: Identifiable, Equatable, Sendable {
    var id: String
    var name: String
    var endpoint: NWEndpoint

    static func == (lhs: DiscoveredMac, rhs: DiscoveredMac) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name
    }
}

enum CompanionClientError: Error, Equatable, LocalizedError {
    case unauthorized
    case badResponse
    case timedOut
    /// The Mac said no, with a reason worth showing (403).
    case forbidden(String)
    /// The Mac is already showing another pairing alert (429).
    case busy
    /// The Mac understood and refused, with a reason worth showing (409 and
    /// other typed refusals).
    case rejected(String)
    /// Too many wrong tries.  The Mac asks the phone to wait (429).
    case throttled(retryAfter: Int)
    /// The Mac's copy of Hog Hunter predates per-phone tokens.
    case tooOld
    /// This connection comes from outside the local network and Tailscale,
    /// where the Mac shows data but accepts no controls and no new pairing.
    case untrustedNetwork

    /// What the person sees.  Without this a thrown error reads as
    /// "The operation couldn't be completed. (HogHunter.CompanionClientError error 1.)"
    var errorDescription: String? {
        switch self {
        case .unauthorized:
            return "The Mac no longer recognizes this iPhone.\u{00A0} Pair it again from the Mac's Settings."
        case .badResponse:
            return "The Mac sent a reply this app could not read.\u{00A0} Update Hog Hunter on both devices."
        case .timedOut:
            return "The Mac did not answer in time.\u{00A0} Check that Hog Hunter is open and the connection is up."
        case .forbidden(let reason), .rejected(let reason):
            return reason
        case .busy:
            return "The Mac is already showing a pairing request."
        case .untrustedNetwork:
            return "Quit, tame, clean, and edit work only on your local network or over Tailscale.\u{00A0} This iPhone can still watch the Mac from here."
        case .tooOld:
            return "This Mac's copy of Hog Hunter is older than this app.\u{00A0} Update it on the Mac."
        case .throttled(let seconds):
            return seconds > 0
                ? "Too many tries.\u{00A0} Wait \(seconds) seconds, then try again."
                : "Too many tries.\u{00A0} Wait a moment, then try again."
        }
    }
}

/// Finds Hog Hunter on the Wi-Fi or connects remotely via Tailscale / Domain.
@MainActor
@Observable
final class CompanionModel {
    private(set) var discovered: [DiscoveredMac] = []
    private(set) var snapshot: CompanionSnapshot?
    /// True when the Mac's snapshot schema is newer or older than this build
    /// understands.  The version rides every snapshot but nothing read it, so
    /// a Mac ahead of the phone silently showed whatever decoded.
    private(set) var snapshotVersionMismatch = false
    private(set) var phase: Phase = .looking
    private(set) var saved: SavedMac?
    var codeDraft = ""
    var codeError: String?
    var isSubmittingCode: Bool { bonjourPairingMethod == .code }
    var isWaitingForApproval: Bool { bonjourPairingMethod == .approval }
    var isPairingNearby: Bool { bonjourPairingMethod != nil }
    var isCleaning = false
    var lastCleanResult: CompanionCleanResponse?
    var cleanError: String?
    /// Set when a control call (exclusions, view, quit, tame) did not go
    /// through, so the dashboard can say so instead of silently doing nothing.
    var controlError: String?
    /// True while a confirmed server action is out.
    var isRunningServerAction = false
    /// The answer to the last server action, shown in a sheet.
    var serverActionOutcome: ServerActionOutcome?
    /// True while a server refresh request is out.
    var isRefreshingServer = false
    /// Why the last server refresh did not start, or nil.
    var serverRefreshNote: String?
    var showCleanDialogRequested = false
    /// When the current Clean request arrived.  The root view only builds the
    /// dashboard when the phase is `.live`, so a link that lands while the Mac
    /// is unreachable would otherwise leave the flag set and pop the
    /// destructive confirmation unprompted once the Mac came back.
    private var cleanRequestAt: Date?
    /// How long a Clean request stays valid.  A cold start still has to launch,
    /// find the Mac and fetch a snapshot before the dashboard exists, so this
    /// is generous -- but short enough that a link is not replayed much later.
    static let cleanRequestLifetime = CleanRequest.lifetime

    /// Records a fetched snapshot, flagging a schema this build does not
    /// understand.  The banner, not a silent decode, answers a version the
    /// phone has never seen.
    private func adoptSnapshot(_ fetched: CompanionSnapshot) {
        lastSuccessfulRefresh = Date()
        snapshot = fetched
        snapshotVersionMismatch = (fetched.version != CompanionService.version)
        // A fresh snapshot in hand retires any poll throttle, including one
        // left over from a previous pairing.
        snapshotRetryAvailableAt = nil
    }

    /// Record a `hoghunter://clean` link as asking for the confirmation now.
    func requestCleanDialog() {
        showCleanDialogRequested = true
        cleanRequestAt = Date()
    }

    /// Take the pending Clean request, returning whether one is still valid.
    /// Cleared either way, so a link is honoured at most once.
    func takeCleanRequest(now: Date = Date()) -> Bool {
        let fresh = CleanRequest.isFresh(
            pending: showCleanDialogRequested,
            issuedAt: cleanRequestAt,
            now: now,
            lifetime: Self.cleanRequestLifetime
        )
        showCleanDialogRequested = false
        cleanRequestAt = nil
        return fresh
    }

    /// The tab a `hoghunter://open/<tab>` link last named, lowercased as
    /// `CompanionDeepLink.openTab` carries it.  Navigation only, so unlike
    /// the Clean request it needs no freshness window: switching tabs
    /// changes nothing on the Mac, and honouring a late tap is harmless.
    var pendingTab: String?

    /// Record a widget tap that named a destination tab.
    func requestTab(_ tab: String) {
        pendingTab = tab
    }

    /// Take the pending tab request, so each tap switches at most once.
    func takeTabRequest() -> String? {
        defer { pendingTab = nil }
        return pendingTab
    }
    /// The row a Sample for 3 Seconds is running on, so the row can say so and
    /// a second tap does not start a second sample.
    var samplingRowId: String?
    // MARK: Disk cleaner (scan, choose, clean)
    /// The Mac's last scan, progress and cleanup history, as of the last fetch.
    var cleanReport: CompanionCleanReport?
    /// The references the person has ticked.  Starts from the Mac's own default.
    var selectedCleanRefs: Set<String> = []
    /// `standard` or `extreme`.
    var cleanTier = "standard"
    /// The person's confirmation of the Extreme notice; asked again each launch.
    var extremeAcknowledged = false
    var isStartingScan = false
    /// True while the phone is polling the Mac's scan.  The scan itself keeps
    /// running on the Mac whether or not the phone is looking.
    var isFollowingScan = false
    /// The scan the Scan button started, so leaving the screen can stop following it.
    var cleanScanTask: Task<Void, Never>?
    /// Set by the screenshot lane's launch flags: the cleaner shows a canned
    /// scan and never asks a Mac for one.
    var isScreenshotMode = false
    var isCleaningSelection = false
    /// Why the last scan or clean did not go, shown inside the cleaner screen.
    var cleanerError: String?
    /// The scan whose defaults `selectedCleanRefs` was last seeded from.
    var seededScanId: String?
    var cleanReportPoll: Task<Void, Never>?
    /// How many settings changes are on their way to the Mac.  A count, not a
    /// flag, so one finishing does not re-enable controls while another is out.
    private(set) var settingsInFlight = 0
    var isApplyingSettings: Bool { settingsInFlight > 0 }
    /// What the Mac said about the last settings change that went through
    /// ("A test message is on its way.").
    var settingsNotice: String?
    /// Why the last settings change did not go through.  Kept apart from
    /// `controlError` because the settings screen is a sheet over the
    /// dashboard, and two alerts on one error cannot both present.
    var settingsError: String?
    /// True from the tap on Run Maintain until the Mac has answered, and a
    /// moment longer while the snapshot catches up, so the button cannot be
    /// tapped twice.
    var isStartingMaintain = false
    /// Why the last Maintain run did not start.  Kept apart from
    /// `controlError`: the maintain screen is pushed over the dashboard, and two
    /// alerts on one error cannot both present.
    var maintainError: String?
    /// Why the last step or threshold change did not go through.  Its own
    /// field, so the run alert and this one never fight for the screen.
    var maintainSettingsError: String?
    private(set) var maintainSettingsInFlight = 0
    var isApplyingMaintainSettings: Bool { maintainSettingsInFlight > 0 }
    private(set) var cleanSettingsInFlight = 0
    var isApplyingCleanSettings: Bool { cleanSettingsInFlight > 0 }
    var statusLine = "Looking for Hog Hunter on this Wi-Fi."
    var isDemoMode = false
    /// Set by the toolbar button and the Cloud Resources widget link.
    var showingCloudResources = false

    var isRemoteSheetPresented = false
    var showForgetConfirm = false
    var remoteHostDraft = ""
    var remotePortDraft = ""
    var remoteCodeDraft = ""
    var remoteNameDraft = ""
    var remoteUseTLS = false
    var remoteConnectError: String?
    var isConnectingRemote = false
    private(set) var remotePairingRequired = false

    /// Whether this saved Mac or remote connection uses HTTPS/TLS.
    func isUsingTLS(for saved: SavedMac?) -> Bool {
        guard let saved else { return remoteUseTLS }
        if let explicit = saved.useTLS { return explicit }
        if let port = saved.remotePort, port == 443 { return true }
        if let host = saved.remoteHost, host.lowercased().hasPrefix("https://") { return true }
        return false
    }
    /// True while the Mac is showing its "Pair this iPhone?" alert.
    private(set) var isWaitingForRemoteApproval = false
    /// False when this iPhone has no Wi-Fi path, so Bonjour cannot find a
    /// Mac and the app should offer Tailscale or a custom address instead.
    private(set) var isOnWiFi = true
    /// The port Hog Hunter listens on unless the Mac says otherwise.
    static let defaultPort = 24240
    /// How long to wait for the person at the Mac to answer the alert.
    static let approvalTimeout: Duration = .seconds(90)
    private var pathMonitor: NWPathMonitor?

    private var browser: NWBrowser?
    private var poll: Task<Void, Never>?
    private var started = false
    private var didBrowse = false
    // Set when the user cancels the pairing sheet.  The 3s poll must not
    // re-enter .code on the next 401 after an explicit cancel; it stays
    // offline until the user starts pairing again.
    private var pairingDismissed = false
    private enum BonjourPairingMethod {
        case code
        case approval
    }
    private var bonjourPairingMethod: BonjourPairingMethod?
    private var bonjourPairTask: Task<Void, Never>?
    /// Why the last pairing attempt failed.  `codeError` carries the words to
    /// show, but its presence alone does not say why: the short-code guard and
    /// an unreachable Mac set it too, and neither means the code was rejected.
    private enum CodeFailure {
        /// The Mac answered and rejected the credential (401).
        case unauthorized
        /// A short code, an unreachable Mac, or anything else.
        case other
    }
    private var codeFailure: CodeFailure?

    private static func failureKind(for error: Error) -> CodeFailure {
        (error as? CompanionClientError) == .unauthorized ? .unauthorized : .other
    }
    private let defaultsKey = "hoghunter.companion.saved"
    private let appGroupSuite = "group.com.simplewithus.hoghunter"

    enum Phase: Equatable {
        case looking
        case choose
        case code(String)
        case live
        case offline
    }

    func start() {
        guard !started else { return }
        started = true
        if ProcessInfo.processInfo.arguments.contains("-HogHunterSample") {
            // An explicitly requested fixture never sends control traffic.
            isDemoMode = true
            snapshot = Self.sample
            if ProcessInfo.processInfo.arguments.contains("-HogHunterIssueActions") {
                // Built from the fixture, not from `snapshot`: reading
                // `snapshot` on the right of `snapshot?.x =` overlaps the write
                // access, and a Debug build traps on it (exclusivity checking),
                // which is what sent this frame to the home screen.
                let issues = Self.sampleIssuesWithActions + (Self.sample.flaggedIssues ?? [])
                snapshot?.flaggedIssues = issues
            }
            phase = .live
            saved = SavedMac(peerID: "sample", name: "Mac", token: "SAMPLE")
            seedScreenshotCleaner()
            // Set before DashboardView exists, so its onAppear consumes the
            // request.  That is the cold-start path the widget's Clean pill hits.
            if ProcessInfo.processInfo.arguments.contains("-HogHunterCleanConfirm") {
                requestCleanDialog()
            }
            return
        }
        saved = loadSaved()
        if saved == nil { CloudResourceStore.shared.setBuiltInHosts([]) }
        // A pre-Keychain blob keeps its token copy until a save strips it.
        // Strip it now, so the secret lives in one place after one launch.
        if let current = saved,
           let data = UserDefaults.standard.data(forKey: defaultsKey),
           let blob = try? JSONDecoder().decode(SavedMac.self, from: data),
           !blob.token.isEmpty,
           CompanionKeychain.readToken(peerID: current.peerID) == current.token {
            persistSaved()
        }
        startBrowser()
        startPathMonitor()
        poll = Task { [weak self] in
            // Jittered so a roomful of phones paired to one Mac do not poll
            // in lockstep and hammer the same second.
            while !Task.isCancelled {
                // Throttled (429): sleep until the Mac lifts it instead of
                // polling through the window.  The header shows the wait.
                let wait = await self?.snapshotRetryRemaining() ?? 0
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(TimeInterval(wait)))
                } else {
                    await self?.refresh()
                    let jitter = Double.random(in: 2.5...3.5)
                    try? await Task.sleep(for: .seconds(jitter))
                }
            }
        }
    }

    func select(_ mac: DiscoveredMac) {
        guard !isDemoMode else { return }
        cancelBonjourPairing()
        refreshGeneration += 1
        codeError = nil
        codeFailure = nil
        pairingDismissed = false
        phase = .code(mac.id)
    }

    func cancelCode() {
        // A completed pairing has already changed the phase to .live.
        guard case .code = phase else { return }
        cancelBonjourPairing()
        // Capture the 401 diagnosis before clearing it: after a pairing-code
        // rotation the Mac answers (with 401), so "did not answer" would be
        // the wrong message.  Read the recorded kind, not `codeError`'s mere
        // presence — a short code and an unreachable Mac set that too, and
        // calling either of those "the code no longer matches" misleads.
        let wasUnauthorized = codeFailure == .unauthorized
        codeError = nil
        codeFailure = nil
        pairingDismissed = true
        if saved == nil {
            phase = discovered.isEmpty ? .looking : .choose
            statusLine = discovered.isEmpty
                ? "Looking for Hog Hunter on this Wi-Fi."
                : "Pick the Mac you want to watch."
            return
        }
        reconcile()
        if case .code = phase {
            if snapshot != nil {
                phase = .live
                statusLine = saved?.name ?? "Hog Hunter"
            } else if let saved, discovered.contains(where: { $0.id == saved.peerID }) {
                // The Mac is still on this Wi-Fi.  Cancel means go back to
                // the picker, not "the Mac did not answer".
                phase = .choose
                statusLine = "Pick the Mac you want to watch."
            } else {
                phase = .offline
                statusLine = wasUnauthorized
                    ? "The code for \(saved?.name ?? "your Mac") no longer matches.\u{00A0} Reconnect to pair again."
                    : "The Mac did not answer."
            }
        }
    }

    func submitCode() {
        startBonjourPairing(.code)
    }

    /// Both actions share one task so changing how to pair requires cancelling first.
    func requestApproval() {
        startBonjourPairing(.approval)
    }

    private func startBonjourPairing(_ method: BonjourPairingMethod) {
        guard bonjourPairTask == nil, case let .code(peerID) = phase else { return }
        guard let mac = discovered.first(where: { $0.id == peerID }) else {
            codeError = "That Mac is no longer on this Wi-Fi.\u{00A0} Keep Hog Hunter open on it, or use Connect by Tailscale or Address."
            codeFailure = .other
            return
        }
        if codeRetryRemaining() > 0 {
            codeError = CompanionFreshness.countdownText(remainingSeconds: codeRetryRemaining()).map { "\($0)." } ?? codeError
            return
        }
        let code = CompanionToken.normalizeCode(codeDraft)
        if method == .code, code.count != 8 {
            codeError = "Enter the 8 character code from Hog Hunter Settings on your Mac."
            codeFailure = .other
            return
        }
        codeError = nil
        bonjourPairingMethod = method
        bonjourPairTask = Task { [weak self] in
            await self?.finishBonjourPairing(method, with: mac, code: code)
        }
    }

    private func cancelBonjourPairing() {
        bonjourPairTask?.cancel()
        bonjourPairTask = nil
        bonjourPairingMethod = nil
        codeDraft = ""
    }

    private func finishBonjourPairing(_ method: BonjourPairingMethod, with mac: DiscoveredMac, code: String) async {
        guard !Task.isCancelled, let attempt = bonjourPairTask else { return }
        defer {
            if bonjourPairTask == attempt {
                bonjourPairTask = nil
                bonjourPairingMethod = nil
            }
        }
        do {
            let token = switch method {
            case .code: try await Self.credential(forCode: code, endpoint: mac.endpoint)
            case .approval: try await Self.approve(endpoint: mac.endpoint)
            }
            try Task.checkCancellation()
            let next = try await Self.fetch(endpoint: mac.endpoint, token: token)
            guard !Task.isCancelled, bonjourPairTask == attempt, phase == .code(mac.id) else { return }
            codeDraft = ""
            acceptPairing(SavedMac(peerID: mac.id, name: mac.name, token: token), snapshot: next)
        } catch {
            guard !Task.isCancelled, bonjourPairTask == attempt, phase == .code(mac.id) else { return }
            noteCodeThrottled(error)
            codeError = method == .code ? Self.codeMessage(for: error) : Self.approvalMessage(for: error)
            codeFailure = Self.failureKind(for: error)
        }
    }

    /// Trades the typed pairing code for this phone's own token, so the Mac
    /// can list it and cut it off alone.  A Mac that predates tokens answers
    /// 404; the code itself then stays the credential, as it always was.
    private static func credential(forCode code: String, endpoint: NWEndpoint, useTLS: Bool? = nil) async throws -> String {
        let name = await deviceName()
        do {
            return try await CompanionConnection.enroll(endpoint: endpoint, code: code, deviceName: name, useTLS: useTLS)
        } catch CompanionClientError.tooOld {
            return code
        } catch CompanionClientError.untrustedNetwork {
            // Off the local network and Tailscale the Mac will not hand out a
            // token, but it still shows data to the code.  Keep the code; the
            // quiet upgrade finishes once the phone is somewhere trusted.
            return code
        }
    }

    /// What to tell the person when typing a code did not work.
    private static func codeMessage(for error: Error) -> String {
        switch error as? CompanionClientError {
        case .unauthorized?:
            return "That code does not match this Mac."
        case .busy?:
            return "The Mac is already showing a pairing request.\u{00A0} Answer it there, then try again."
        case .timedOut?:
            return "The Mac did not answer in time.\u{00A0} Check that Hog Hunter is open on the Mac with Share With iPhone on, then try again."
        case .throttled?, .forbidden?, .rejected?, .tooOld?, .untrustedNetwork?:
            return describe(error)
        default:
            if let hint = transportHint(error) { return hint }
            return "The Mac did not answer.\u{00A0} Check that Share With iPhone is on, Hog Hunter is open on the Mac, and both devices share the same Wi-Fi (or the Mac is reachable over Tailscale)."
        }
    }

    private static func approve(endpoint: NWEndpoint, useTLS: Bool? = nil) async throws -> String {
        let name = await deviceName()
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask { try await CompanionConnection.requestPair(endpoint: endpoint, deviceName: name, useTLS: useTLS) }
            group.addTask {
                try await Task.sleep(for: approvalTimeout)
                throw CompanionClientError.timedOut
            }
            guard let value = try await group.next() else { throw CompanionClientError.badResponse }
            group.cancelAll()
            return value
        }
    }

    private static func deviceName() async -> String {
        #if canImport(UIKit)
        return await MainActor.run { UIDevice.current.name }
        #else
        return "iPhone"
        #endif
    }

    private static func approvalMessage(for error: Error) -> String {
        switch error as? CompanionClientError {
        case .forbidden(let reason)?: return reason
        case .busy?: return "The Mac is already showing a pairing request.\u{00A0} Answer it there, then try again."
        case .timedOut?: return "No one answered on the Mac.\u{00A0} Try again, or type the code from Hog Hunter Settings."
        case .throttled?, .tooOld?, .rejected?, .untrustedNetwork?: return describe(error)
        default:
            if let hint = transportHint(error) { return hint }
            return "The Mac did not answer.\u{00A0} Check that Hog Hunter is open and Share With iPhone is on."
        }
    }

    /// Names the transport failure behind a pairing attempt, so a refused
    /// connection, a dead address, or a misspelled Tailscale name does not
    /// all read as "the Mac did not answer".
    private static func transportHint(_ error: Error) -> String? {
        guard let nw = error as? NWError else { return nil }
        switch nw {
        case .posix(let code):
            switch code {
            case .ECONNREFUSED:
                return "The Mac refused the connection.\u{00A0} Open Hog Hunter on it and turn on Share With iPhone in Settings."
            case .ETIMEDOUT:
                return "Nothing answered at that address.\u{00A0} Check the address and the port, and that Tailscale is connected on both devices if you connect that way."
            case .EHOSTUNREACH, .EHOSTDOWN, .ENETUNREACH, .ENETDOWN:
                return "That address cannot be reached from here.\u{00A0} If you connect over Tailscale, check it is connected on both devices."
            default:
                return nil
            }
        case .dns:
            return "That name did not resolve.\u{00A0} Check the spelling of the Tailscale name or domain."
        default:
            return nil
        }
    }

    private func startPathMonitor() {
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let wifi = path.status == .satisfied && path.usesInterfaceType(.wifi)
            Task { @MainActor in self?.isOnWiFi = wifi }
        }
        monitor.start(queue: .global(qos: .utility))
        pathMonitor = monitor
    }

    func forget() {
        cancelBonjourPairing()
        cancelRemoteConnect()
        isDemoMode = false
        invalidateConnectionData()
        clearWidgetData()
        remotePairingRequired = false
        if let peerID = saved?.peerID {
            CompanionKeychain.deleteToken(peerID: peerID)
        }
        saved = nil
        codeError = nil
        codeFailure = nil
        pairingDismissed = false
        UserDefaults.standard.removeObject(forKey: defaultsKey)
        reconcile()
    }

    func enterDemoMode() {
        cancelBonjourPairing()
        cancelRemoteConnect()
        invalidateConnectionData()
        isDemoMode = true
        let now = Date()
        var sample = Self.sample
        sample.maintain = Self.sampleMaintain(now: now)
        sample.server = Self.sampleServer(now: now)
        snapshot = sample
        phase = .live
    }

    private func renewDemoServerIfNeeded(now: Date = Date()) {
        if snapshot?.server?.resolvedState(now: now) != .ok {
            snapshot?.server = Self.sampleServer(now: now)
        }
    }

    func exitDemoMode() {
        invalidateConnectionData()
        isDemoMode = false
        if remotePairingRequired {
            phase = .offline
            return
        }
        // Only say "looking" when nothing is saved.  For a saved Mac that page
        // tells the person to open Hog Hunter and turn on Share With iPhone,
        // which is false: the Mac is still paired and the next poll refills
        // the dashboard.  Its statusLine would not show either, because the
        // page renders a fixed message and only .offline uses statusLine.
        if saved == nil {
            phase = .looking
            statusLine = "Looking for Hog Hunter on this Wi-Fi."
        }
        reconcile()
    }

    /// Quits the app or process in `row`.  The Mac acts on the whole row, so
    /// quitting an app closes all of its processes, each after a live check
    /// that the pid still belongs to the process the Mac showed.
    func quitProcess(row: CompanionRow, force: Bool = false) async -> CompanionQuitResponse {
        let pid = row.pid ?? 0
        if isDemoMode {
            if let index = snapshot?.rows.firstIndex(where: { $0.id == row.id }) {
                snapshot?.rows.remove(at: index)
            }
            snapshot?.cpuRows?.removeAll(where: { $0.id == row.id })
            snapshot?.memoryRows?.removeAll(where: { $0.id == row.id })
            return CompanionQuitResponse(
                status: force ? "forced" : "asked",
                pid: pid,
                name: row.name,
                message: "\(force ? "Force quit" : "Quit") command delivered to Mac.",
                error: nil
            )
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            return CompanionQuitResponse(status: "failed", pid: pid, name: row.name, message: nil, error: "Not connected to Mac.")
        }
        do {
            let resp = try await CompanionConnection.triggerQuit(endpoint: endpoint, token: saved.token, pid: pid, rowId: row.id, force: force, useTLS: isUsingTLS(for: saved))
            Task { await refresh() }
            return resp
        } catch {
            return CompanionQuitResponse(status: "failed", pid: pid, name: row.name, message: nil, error: Self.describe(error))
        }
    }

    func tameProcess(row: CompanionRow, action: String = "tame") async -> CompanionTameResponse {
        let pid = row.pid ?? 0
        if isDemoMode {
            if let index = snapshot?.rows.firstIndex(where: { $0.id == row.id }) {
                snapshot?.rows[index].isTamed = (action == "tame")
            }
            if let index = snapshot?.cpuRows?.firstIndex(where: { $0.id == row.id }) {
                snapshot?.cpuRows?[index].isTamed = (action == "tame")
            }
            if let index = snapshot?.memoryRows?.firstIndex(where: { $0.id == row.id }) {
                snapshot?.memoryRows?[index].isTamed = (action == "tame")
            }
            return CompanionTameResponse(
                status: "success",
                pid: pid,
                name: row.name,
                isTamed: action == "tame",
                message: action == "tame" ? "Slowed down so it uses less of the Mac." : "Back to normal speed.",
                error: nil
            )
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            return CompanionTameResponse(status: "failed", pid: pid, name: row.name, isTamed: false, message: nil, error: "Not connected to Mac.")
        }
        do {
            let resp = try await CompanionConnection.triggerTame(endpoint: endpoint, token: saved.token, pid: pid, rowId: row.id, action: action, useTLS: isUsingTLS(for: saved))
            Task { await refresh() }
            return resp
        } catch {
            return CompanionTameResponse(status: "failed", pid: pid, name: row.name, isTamed: false, message: nil, error: Self.describe(error))
        }
    }

    /// Runs Sample for 3 Seconds on the Mac for `row`.  The report stays on
    /// the Mac; the reply names it and lists the busiest call sites.
    func sampleProcess(row: CompanionRow) async -> CompanionSampleResponse {
        guard samplingRowId == nil else {
            return CompanionSampleResponse(status: "busy", name: row.name, error: "A sample is already running.\u{00A0} Wait for it to finish.")
        }
        samplingRowId = row.id
        defer { samplingRowId = nil }
        if isDemoMode {
            try? await Task.sleep(for: .seconds(1))
            return Self.sampleSampleResponse(name: row.name, rowId: row.pid ?? 0)
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            return CompanionSampleResponse(status: "failed", name: row.name, error: "Not connected to Mac.")
        }
        do {
            return try await CompanionConnection.triggerSample(endpoint: endpoint, token: saved.token, rowId: row.id, useTLS: isUsingTLS(for: saved))
        } catch {
            return CompanionSampleResponse(status: "failed", name: row.name, error: Self.describe(error))
        }
    }

    /// The address server actions go to.  A phone at home usually polls over
    /// Bonjour, which the Mac refuses for these, so a saved Tailscale address
    /// wins here even while the local one is in use for everything else.  Nil
    /// when this phone has no way to reach the Mac over Tailscale.
    func serverControlEndpoint(for saved: SavedMac) -> NWEndpoint? {
        if let remote = manualEndpoint(for: saved),
           CompanionPeer.isTailscaleEndpoint(remote, usesTLS: isUsingTLS(for: saved)) { return remote }
        guard let active = activeEndpoint(for: saved),
              CompanionPeer.isTailscaleEndpoint(active, usesTLS: isUsingTLS(for: saved)) else { return nil }
        return active
    }

    /// Whether this phone can offer server actions as if they would work.  The
    /// Mac still decides from the socket.
    var serverControlsReachable: Bool {
        if isDemoMode && ProcessInfo.processInfo.arguments.contains("-HogHunterSample") { return true }
        guard let saved else { return false }
        return serverControlEndpoint(for: saved) != nil
    }

    static let serverActionsNeedFreshReading = "Refresh the server reading before using server controls."

    /// Runs one server action the person has confirmed.  One at a time on the
    /// phone, as on the Mac.  The answer lands in `serverActionOutcome`.
    func runServerAction(_ action: CompanionServerActionRequest, rowName: String) async {
        guard !isRunningServerAction else { return }
        if isDemoMode { renewDemoServerIfNeeded() }
        if snapshot?.server?.resolvedState() != .ok {
            serverActionOutcome = ServerActionOutcome(
                title: rowName,
                response: CompanionServerActionResponse(status: "staleReading", error: Self.serverActionsNeedFreshReading)
            )
            return
        }
        isRunningServerAction = true
        defer { isRunningServerAction = false }
        if isDemoMode {
            try? await Task.sleep(for: .seconds(1))
            serverActionOutcome = ServerActionOutcome(title: rowName, response: Self.sampleServerAnswer(action, rowName: rowName))
            return
        }
        guard let saved, let endpoint = serverControlEndpoint(for: saved) else {
            serverActionOutcome = ServerActionOutcome(title: rowName, response: CompanionServerActionResponse(status: "tailscaleRequired", error: CompanionServerControl.tailscaleOnlyNote))
            return
        }
        do {
            let response = try await CompanionConnection.triggerServerAction(endpoint: endpoint, token: saved.token, action: action, useTLS: false)
            serverActionOutcome = ServerActionOutcome(title: rowName, response: response)
        } catch {
            // Not knowing is not the same as nothing having happened.
            let text = "The Mac did not answer, so the outcome is not known.\u{00A0} Check the server before trying again.\u{00A0} \(Self.describe(error))"
            serverActionOutcome = ServerActionOutcome(title: rowName, response: CompanionServerActionResponse(status: "unknown", error: text))
        }
        await refresh()
    }

    /// Asks the Mac to read the server again, then re-polls the snapshot while
    /// the read lands.  Needs no confirmation: it changes nothing anywhere.
    func refreshServer() async {
        guard !isRefreshingServer else { return }
        if serverRefreshRetryRemaining() > 0 {
            serverRefreshNote = CompanionFreshness.countdownText(remainingSeconds: serverRefreshRetryRemaining()).map { "\($0)." }
            return
        }
        isRefreshingServer = true
        defer { isRefreshingServer = false }
        serverRefreshNote = nil
        if isDemoMode {
            try? await Task.sleep(for: .seconds(1))
            if isDemoMode, !Task.isCancelled {
                snapshot?.server = Self.sampleServer(now: Date())
            }
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved), CompanionPeer.isTrustedEndpoint(endpoint) else {
            serverRefreshNote = Self.controlNetworkNote
            await refresh()
            return
        }
        let started = ContinuousClock.now
        do {
            let response = try await CompanionConnection.triggerServerRefresh(endpoint: endpoint, token: saved.token, useTLS: isUsingTLS(for: saved))
            if let wait = response.retryAfter, wait > 0 {
                serverRefreshRetryAvailableAt = Date().addingTimeInterval(TimeInterval(wait))
            } else if response.isStarted {
                serverRefreshRetryAvailableAt = nil
            }
            if !response.isStarted { serverRefreshNote = response.displayText }
        } catch {
            serverRefreshNote = "The Mac did not answer, so the server was not refreshed.\u{00A0} \(Self.describe(error))"
        }
        // Whatever the Mac said, the snapshot is read again: a pull still
        // re-polls.  Only a started read is worth waiting for, and a read over
        // SSH takes a few seconds, so poll at 3 and 6 seconds from the start.
        guard serverRefreshNote == nil else {
            await refresh()
            return
        }
        for checkpoint in Self.serverRefreshCheckpoints {
            let remaining = checkpoint - (ContinuousClock.now - started)
            if remaining > .zero { try? await Task.sleep(for: remaining) }
            await refresh()
        }
    }

    /// When the phone polls after a started refresh, each measured from the tap.
    static let serverRefreshCheckpoints: [Duration] = [.seconds(3), .seconds(6)]

    /// The Flagged Issues the screenshot lane shows with their buttons.  Kept
    /// out of the sample snapshot, so the other frames stay as they were.
    static let sampleIssuesWithActions: [CompanionFlaggedIssue] = [
        CompanionFlaggedIssue(
            id: CompanionFlaggedIssue.quitIssueID(forRow: "node"),
            title: "Runaway CPU Hog: node",
            message: "Using 310% of one core.",
            priority: 0,
            priorityText: "Critical",
            host: "Mac",
            category: "CPU",
            action: CompanionIssueAction.quit.rawValue
        ),
        CompanionFlaggedIssue(
            id: "mac.disk.low",
            title: "Mac Boot Drive Space Low",
            message: "21.4 GB remaining (91% used).",
            priority: 1,
            priorityText: "High",
            host: "Mac",
            category: "Storage",
            action: CompanionIssueAction.clean.rawValue
        ),
        CompanionFlaggedIssue(
            id: "server.unreachable",
            title: "Remote Server Unreadable",
            message: "The connection timed out.",
            priority: 1,
            priorityText: "High",
            host: CompanionFlaggedIssue.serverHost,
            category: "Service",
            action: CompanionIssueAction.retry.rawValue
        ),
    ]

    /// What finished server actions look like in demo mode and the screenshot lane.
    static func sampleServerAnswer(_ action: CompanionServerActionRequest, rowName: String) -> CompanionServerActionResponse {
        switch action {
        case .process(_, "sample"):
            return CompanionServerActionResponse(status: "acted", message: "Sampled \(rowName) for 3 seconds", name: rowName, sampleText: "{\n  \"cpu_percent\" : 42.5,\n  \"duration_seconds\" : 3,\n  \"rss_bytes\" : 922746880,\n  \"state\" : \"running\"\n}")
        case .process, .workload:
            return CompanionServerActionResponse(status: "acted", message: "Done: \(rowName).", name: rowName)
        case .maintain(let mode, let strategies, _, _):
            let scan = mode == "scan"
            let candidateSize: UInt64 = 128 * 1_048_576
            let rows = strategies.map { id in
                CompanionServerMaintenanceRow(
                    id: id,
                    title: ServerActionOutcome.strategyTitle(id),
                    detail: scan ? "12 eligible records · \(iPhoneStorage.format(bytes: candidateSize)) candidate size" :
                        "12 eligible records; 12 cleanup attempts"
                )
            }
            return CompanionServerActionResponse(
                status: "acted",
                message: scan ? "Read-only scan completed; eligible items are listed below." : "Selected server maintenance completed.",
                maintenance: CompanionServerMaintenanceSummary(
                    mode: mode,
                    status: scan ? "planned" : "ran",
                    strategies: rows,
                    removedBytesText: scan ? nil : "3.1 GB",
                    observedChangeText: scan ? nil : "+3.4 GB",
                    reclaimableBytesText: scan ? iPhoneStorage.format(bytes: candidateSize * UInt64(rows.count)) : nil,
                    reclaimableComplete: scan ? true : nil
                )
            )
        }
    }

    /// Asks the Mac to start a full Maintain run.  The Mac answers at once
    /// and runs it by itself, so this returns when the run has started; the
    /// snapshot then shows it running.  A refusal lands in `maintainError`.
    func runMaintain() async {
        guard !isStartingMaintain else { return }
        maintainError = nil
        isStartingMaintain = true
        defer { isStartingMaintain = false }
        if isDemoMode {
            snapshot?.maintain?.isRunning = true
            try? await Task.sleep(for: .seconds(4))
            snapshot?.maintain = Self.sampleMaintain(now: Date(), endedSecondsAgo: 0)
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            maintainError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        do {
            let res = try await CompanionConnection.triggerMaintainRun(endpoint: endpoint, token: saved.token, useTLS: isUsingTLS(for: saved))
            if res.status != "started" {
                maintainError = res.error ?? res.message ?? "The Mac did not start a run."
            }
        } catch {
            maintainError = Self.describe(error)
        }
        // The Mac marks the run as going just after it answers.
        try? await Task.sleep(for: .milliseconds(600))
        await refresh()
    }

    /// Sends a step or threshold change to the Mac.  The Mac checks every
    /// value and applies the change whole or not at all; a refusal lands in
    /// `maintainSettingsError`.
    func updateMaintainSettings(_ update: CompanionMaintainSettingsRequest) async {
        maintainSettingsError = nil
        if isDemoMode {
            guard var maintain = snapshot?.maintain else { return }
            for (id, enabled) in update.stepEnabled ?? [:] {
                if let index = maintain.stepSettings?.firstIndex(where: { $0.stepId == id }) {
                    maintain.stepSettings?[index].isEnabled = enabled
                }
            }
            if let value = update.lowFreeGiB { maintain.tuning?.lowFreeGiB = value }
            if let value = update.worktreeRetireMinDays { maintain.tuning?.worktreeRetireMinDays = value }
            if let value = update.pm2LogsCapMB { maintain.tuning?.pm2LogsCapMB = value }
            snapshot?.maintain = maintain
            return
        }
        guard controlsReachable else {
            maintainSettingsError = Self.controlNetworkNote
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            maintainSettingsError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        maintainSettingsInFlight += 1
        defer { maintainSettingsInFlight -= 1 }
        do {
            let res = try await CompanionConnection.triggerMaintainSettingsUpdate(endpoint: endpoint, token: saved.token, update: update, useTLS: isUsingTLS(for: saved))
            if res.status != "ok" {
                maintainSettingsError = res.error ?? "The Mac did not accept that change."
            }
        } catch {
            maintainSettingsError = Self.describe(error)
        }
        // The Mac saves the change just after it answers.
        try? await Task.sleep(for: .milliseconds(600))
        await refresh()
    }

    /// Sends the temp file minimum to the Mac.  A refusal lands in
    /// `cleanerError`, inside the cleaner screen.
    func updateTempFileMinimumHours(_ hours: Double) async {
        cleanerError = nil
        let update = CompanionCleanSettingsRequest(tempFileMinimumHours: hours)
        if isDemoMode {
            snapshot?.storage?.tempFileMinimumHours = hours
            return
        }
        guard controlsReachable else {
            cleanerError = Self.controlNetworkNote
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            cleanerError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        let connection = connectionID
        cleanSettingsInFlight += 1
        defer {
            if connection == connectionID { cleanSettingsInFlight -= 1 }
        }
        do {
            let res = try await CompanionConnection.triggerCleanSettingsUpdate(endpoint: endpoint, token: saved.token, update: update, useTLS: isUsingTLS(for: saved))
            guard connection == connectionID else { return }
            if res.status != "ok" {
                cleanerError = res.error ?? "The Mac did not accept that change."
            }
        } catch CompanionClientError.unauthorized {
            handleRejectedCredential(saved, connection: connection)
            return
        } catch {
            guard connection == connectionID else { return }
            cleanerError = Self.describe(error)
        }
        try? await Task.sleep(for: .milliseconds(400))
        guard connection == connectionID else { return }
        await refresh()
    }

    /// Demo mode only: shows clean progress on the dashboard without a Mac.
    func demoSetCleanProgress(_ progress: CompanionCleanProgress) {
        snapshot?.cleanProgress = progress
    }

    /// What a finished Sample for 3 Seconds looks like, for demo mode and the
    /// screenshot lane.
    static func sampleSampleResponse(name: String, rowId: Int32) -> CompanionSampleResponse {
        CompanionSampleResponse(
            status: "ok",
            name: name,
            message: "Sampled \(name) for 3 seconds.\u{00A0} The report is on the Mac in Logs/HogHunter.",
            fileName: "\(name)-\(rowId)-20261009-101500.txt",
            bytes: 412_000,
            summary: [
                "__psynch_cvwait  (in libsystem_kernel.dylib)        1840",
                "mach_msg2_trap  (in libsystem_kernel.dylib)        1212",
                "-[NSApplication run]  (in AppKit)        96",
            ]
        )
    }

    /// Sends a settings change to the Mac.  The Mac checks every value; a
    /// refusal lands in `settingsError` and a success in `settingsNotice`.
    func updateSettings(_ update: CompanionSettingsUpdateRequest) async {
        settingsNotice = nil
        settingsError = nil
        if isDemoMode {
            guard var settings = snapshot?.settings else { return }
            if let value = update.refreshInterval { settings.refreshInterval = value }
            if let value = update.alertsEnabled { settings.alertsEnabled = value }
            if let value = update.alertThresholdPercent { settings.alertThresholdPercent = value }
            if let value = update.alertSustainedMinutes { settings.alertSustainedMinutes = value }
            if let value = update.appearance { settings.appearance = value }
            if let value = update.backgroundRefreshInterval { settings.backgroundRefreshInterval = value }
            if let value = update.menuBarLabelMode { settings.menuBarLabelMode = value }
            if let value = update.launchesAtLogin { settings.launchesAtLogin = value }
            if let url = update.webhookURL {
                settings.webhookConfigured = !url.isEmpty
                settings.webhookHost = url.isEmpty ? nil : URL(string: url)?.host
                if url.isEmpty { settings.webhookStatus = nil }
            }
            if update.testWebhook == true {
                settings.webhookStatus = "Delivered (200) at 10:15:00 AM"
                settingsNotice = "Settings updated.\u{00A0} A test message is on its way."
            }
            snapshot?.settings = settings
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            settingsError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        // The webhook address is a secret and this link is not encrypted.  The
        // Mac would refuse a control from outside your network, but it has read
        // the request by then, so the phone does not send it.
        if let url = update.webhookURL, !url.isEmpty, !CompanionPeer.isTrustedEndpoint(endpoint) {
            settingsError = "The webhook address is a secret, so this iPhone sends it only over your local network or Tailscale.\u{00A0} Connect that way, then try again."
            return
        }
        settingsInFlight += 1
        defer { settingsInFlight -= 1 }
        do {
            let res = try await CompanionConnection.triggerSettingsUpdate(endpoint: endpoint, token: saved.token, update: update, useTLS: isUsingTLS(for: saved))
            if res.status == "ok" {
                settingsNotice = res.message
            } else {
                settingsError = res.error ?? "The Mac did not accept that change."
            }
        } catch {
            settingsError = Self.describe(error)
        }
        // The Mac applies the change on its main thread just after it answers.
        try? await Task.sleep(for: .milliseconds(400))
        await refresh()
    }

    func toggleCategoryExclusion(id: String) async {
        if isDemoMode {
            guard var storage = snapshot?.storage else { return }
            var breakdown = storage.categoryBreakdown ?? []
            if let idx = breakdown.firstIndex(where: { $0.id == id }) {
                breakdown[idx].isExcluded.toggle()
                storage.categoryBreakdown = breakdown
                var excluded = storage.excludedCategories ?? []
                let catTitle = breakdown[idx].title
                if breakdown[idx].isExcluded {
                    if !excluded.contains(catTitle) { excluded.append(catTitle) }
                } else {
                    excluded.removeAll { $0 == catTitle }
                }
                storage.excludedCategories = excluded
                snapshot?.storage = storage
            }
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerExclusionsUpdate(endpoint: endpoint, token: token, toggleCategory: id, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    func addExcludedPath(_ path: String) async {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if isDemoMode {
            guard var storage = snapshot?.storage else { return }
            var paths = storage.excludedPaths ?? []
            if !paths.contains(trimmed) {
                paths.append(trimmed)
                storage.excludedPaths = paths
                storage.excludedPathsCount = paths.count
                snapshot?.storage = storage
            }
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerExclusionsUpdate(endpoint: endpoint, token: token, addPath: trimmed, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    func removeExcludedPath(_ path: String) async {
        if isDemoMode {
            guard var storage = snapshot?.storage else { return }
            var paths = storage.excludedPaths ?? []
            paths.removeAll { $0 == path }
            storage.excludedPaths = paths
            storage.excludedPathsCount = paths.count
            snapshot?.storage = storage
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerExclusionsUpdate(endpoint: endpoint, token: token, removePath: path, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    func switchWindow(_ window: String) async {
        if isDemoMode {
            snapshot?.window = window
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerViewUpdate(endpoint: endpoint, token: token, window: window, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    func switchGrouping(_ grouping: String) async {
        if isDemoMode {
            snapshot?.grouping = grouping
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerViewUpdate(endpoint: endpoint, token: token, grouping: grouping, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    func switchCpuScale(_ scale: String) async {
        if isDemoMode {
            snapshot?.cpuScale = scale
            return
        }
        await sendControl { endpoint, token, useTLS in
            let res = try await CompanionConnection.triggerViewUpdate(endpoint: endpoint, token: token, cpuScale: scale, useTLS: useTLS)
            return (res.status == "ok", res.message)
        }
    }

    /// Counts the sort requests the phone has sent.  Two taps can overlap,
    /// so each request carries the generation it was made in and a reply for
    /// an older one is dropped: the Mac never ends on a sort the person has
    /// already moved past.
    private var sortGeneration: Int = 0
    /// The sort request in flight, so a newer one cancels it instead of
    /// racing it to the Mac.
    private var sortTask: Task<Void, Never>?

    /// Sets the Mac's list sort and the direction the list runs in, so the
    /// phone's list and the Mac's list agree about which app is on top.
    ///
    /// A newer request cancels the one before it and takes the sort with it,
    /// so the last tap is the sort the Mac ends on.
    func switchSort(_ sort: String, ascending: Bool) async {
        // The generation moves first, so the request being cancelled already
        // counts as superseded and cannot report itself as a failure.
        sortGeneration += 1
        let generation = sortGeneration
        sortTask?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.performSort(sort, ascending: ascending, generation: generation)
        }
        sortTask = task
        await task.value
    }

    /// One sort request.  The generation is checked before the request and
    /// after the reply, so a superseded request never reaches the Mac, never
    /// becomes an error the dashboard shows, and never touches the snapshot.
    private func performSort(_ sort: String, ascending: Bool, generation: Int) async {
        guard generation == sortGeneration else { return }
        if isDemoMode {
            var settings = snapshot?.settings
            settings?.sort = sort
            settings?.sortAscending = ascending
            snapshot?.settings = settings
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            controlError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        do {
            // Checked again right before the request: a newer request has
            // taken the sort, so this one never reaches the Mac.
            guard generation == sortGeneration else { return }
            let res = try await CompanionConnection.triggerViewUpdate(
                endpoint: endpoint,
                token: saved.token,
                sort: sort,
                sortAscending: ascending,
                useTLS: isUsingTLS(for: saved)
            )
            // A newer request owns the sort now, so this reply is dropped.
            guard generation == sortGeneration else { return }
            if res.status != "ok" {
                controlError = res.message ?? "The Mac did not accept that change."
            }
            await refresh()
            guard generation == sortGeneration else { return }
            // The Mac's reply names the sort it is now using, and it applies
            // the change after it answers, so the reply is the newer word on
            // the sort than the snapshot that was fetched just now.
            applyMacSort(res.sort, ascending: res.sortAscending)
        } catch {
            guard generation == sortGeneration else { return }
            controlError = Self.describe(error)
            await refresh()
        }
    }

    /// Records the sort the Mac says it is now using, so the phone's list
    /// agrees with the Mac before the next snapshot arrives.
    private func applyMacSort(_ sort: String, ascending: Bool) {
        var settings = snapshot?.settings
        settings?.sort = sort
        settings?.sortAscending = ascending
        snapshot?.settings = settings
    }

    /// Runs one edit on the Mac and refreshes.  A failure lands in
    /// `controlError` for the dashboard to show, never in a silent catch.
    private func sendControl(_ call: (_ endpoint: NWEndpoint, _ token: String, _ useTLS: Bool?) async throws -> (ok: Bool, message: String?)) async {
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            controlError = "Not connected to your Mac.\u{00A0} Wait for Hog Hunter to find it, then try again."
            return
        }
        do {
            let outcome = try await call(endpoint, saved.token, isUsingTLS(for: saved))
            if !outcome.ok {
                controlError = outcome.message ?? "The Mac did not accept that change."
            }
            await refresh()
        } catch {
            controlError = Self.describe(error)
            await refresh()
        }
    }

    /// A sentence for any error a control call can throw.
    static func describe(_ error: Error) -> String {
        if let known = error as? CompanionClientError, let text = known.errorDescription {
            return text
        }
        if error is CancellationError {
            return "The request was cancelled."
        }
        return "Could not reach the Mac.\u{00A0} Check that Hog Hunter is open and Share With iPhone is on."
    }

    func mac(for peerID: String) -> DiscoveredMac? {
        discovered.first { $0.id == peerID }
    }

    func activeEndpoint(for saved: SavedMac) -> NWEndpoint? {
        if let mac = discovered.first(where: { $0.id == saved.peerID }) {
            return mac.endpoint
        }
        return manualEndpoint(for: saved)
    }

    private func manualEndpoint(for saved: SavedMac) -> NWEndpoint? {
        guard let host = saved.remoteHost, CompanionReach.keepsManualHost(host),
              let portNumber = UInt16(exactly: saved.remotePort ?? Self.defaultPort),
              portNumber > 0, let port = NWEndpoint.Port(rawValue: portNumber) else { return nil }
        return NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: port)
    }

    /// True when the active link is one the Mac takes controls on: the local
    /// network or Tailscale.  Anything else answers 403, so the phone does
    /// not offer buttons that cannot work.
    var controlsReachable: Bool {
        // Only the inert launch fixture may present controls without an endpoint.
        if isDemoMode && ProcessInfo.processInfo.arguments.contains("-HogHunterSample") { return true }
        guard let saved, let endpoint = activeEndpoint(for: saved) else { return false }
        return CompanionPeer.isTrustedEndpoint(endpoint)
    }

    /// Why a control button is hidden.  The network reason when the Mac opted
    /// in but this link is not one it takes controls on, else the opt-in note.
    static let controlNetworkNote = "Controls work only on your local network or over Tailscale.\u{00A0} Connect that way, then try again."

    func controlOffNote(optedIn: Bool, optInNote: String) -> String {
        optedIn ? Self.controlNetworkNote : optInNote
    }

    private var remoteConnectTask: Task<Void, Never>?

    func presentRemoteConnect() {
        guard !isRemoteSheetPresented else { return }
        cancelCode()
        remoteHostDraft = saved?.remoteHost ?? ""
        remotePortDraft = saved?.remoteHost == nil ? "" : String(saved?.remotePort ?? Self.defaultPort)
        remoteCodeDraft = ""
        remoteNameDraft = saved?.name ?? ""
        remoteUseTLS = saved?.remoteHost != nil && isUsingTLS(for: saved)
        remoteConnectError = nil
        isRemoteSheetPresented = true
    }

    func startRemoteConnect() {
        guard isRemoteSheetPresented, remoteConnectTask == nil, codeRetryRemaining() == 0 else { return }
        remoteConnectTask = Task { [weak self] in
            await self?.connectRemote()
        }
    }

    func cancelRemoteConnect() {
        remoteConnectTask?.cancel()
        remoteConnectTask = nil
        isRemoteSheetPresented = false
        remoteCodeDraft = ""
        isConnectingRemote = false
        isWaitingForRemoteApproval = false
    }

    private func connectRemote() async {
        guard !Task.isCancelled else { return }
        let attempt = remoteConnectTask
        defer {
            if remoteConnectTask == attempt {
                remoteConnectTask = nil
                isConnectingRemote = false
                isWaitingForRemoteApproval = false
            }
        }
        let address: CompanionPeer.ManualAddress
        do {
            address = try CompanionPeer.parseManualAddress(
                remoteHostDraft,
                port: remotePortDraft,
                useTLS: remoteUseTLS,
                defaultPort: Self.defaultPort
            )
        } catch {
            switch error {
            case .invalidHost:
                remoteConnectError = "Enter a Tailscale MagicDNS name, IP address, or domain."
            case .invalidPort:
                remoteConnectError = "Enter a port number from 1 to 65535."
            }
            return
        }

        let rawCode = remoteCodeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = CompanionToken.normalizeCode(rawCode)
        guard rawCode.isEmpty || code.count == 8 else {
            remoteConnectError = "The Pairing Code is 8 characters.\u{00A0} Leave it blank to approve on the Mac instead."
            return
        }

        isConnectingRemote = true
        remoteConnectError = nil
        let host = address.host
        let port = Int(address.port.rawValue)
        let endpoint = NWEndpoint.hostPort(host: NWEndpoint.Host(host), port: address.port)
        do {
            let token: String
            if rawCode.isEmpty {
                isWaitingForRemoteApproval = true
                token = try await Self.approve(endpoint: endpoint, useTLS: address.useTLS)
            } else {
                token = try await Self.credential(forCode: code, endpoint: endpoint, useTLS: address.useTLS)
            }
            guard !Task.isCancelled, remoteConnectTask == attempt else { return }
            isWaitingForRemoteApproval = false
            let fetched = try await Self.fetch(endpoint: endpoint, token: token, useTLS: address.useTLS)
            guard !Task.isCancelled, remoteConnectTask == attempt, isRemoteSheetPresented else { return }
            let trimmedName = remoteNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            let displayName = trimmedName.isEmpty ? fetched.hostName : trimmedName
            let peerID = "remote-\(host):\(port)"
            let mac = SavedMac(peerID: peerID, name: displayName, token: token, remoteHost: host, remotePort: port, useTLS: address.useTLS)
            acceptPairing(mac, snapshot: fetched)
            remoteCodeDraft = ""
            isRemoteSheetPresented = false
        } catch {
            guard !Task.isCancelled, remoteConnectTask == attempt, isRemoteSheetPresented else { return }
            if let error = error as? CompanionClientError, error != .badResponse {
                noteCodeThrottled(error)
                remoteConnectError = error == .unauthorized
                    ? "Pairing Code does not match this Mac."
                    : Self.approvalMessage(for: error)
            } else if let hint = Self.transportHint(error) {
                remoteConnectError = hint
            } else {
                remoteConnectError = "Could not reach \(host) on port \(port).\u{00A0} Check that Hog Hunter is open on the Mac, Share With iPhone is on, and Tailscale or Cloudflare Tunnel is connected."
            }
        }
    }

    private func acceptPairing(_ mac: SavedMac, snapshot fetched: CompanionSnapshot) {
        invalidateConnectionData()
        isDemoMode = false
        saved = mac
        persistSaved()
        remotePairingRequired = false
        pairingDismissed = false
        codeError = nil
        codeFailure = nil
        codeRetryAvailableAt = nil
        lastUpgradeAttempt = .distantPast
        macPredatesTokens = false
        adoptSnapshot(fetched)
        phase = .live
        statusLine = mac.remoteHost != nil ? "\(mac.name) (Remote)" : mac.name
        storeSnapshotForWidgets(fetched, replacingConnection: true)
    }

    /// Identifies the current pairing (or Sample Data) across ordinary snapshot polls.
    private(set) var connectionID = UUID()

    private func invalidateConnectionData() {
        connectionID = UUID()
        refreshGeneration += 1
        snapshot = nil
        snapshotVersionMismatch = false
        lastSuccessfulRefresh = .distantPast
        snapshotRetryAvailableAt = nil
        lastCleanResult = nil
        cleanError = nil
        isCleaning = false
        isCleaningSelection = false
        cleanSettingsInFlight = 0
        cleanTier = "standard"
        showCleanDialogRequested = false
        cleanRequestAt = nil
        resetCleaner()
    }

    /// How long a widget timeline reload is rate limited to.  The widget sets
    /// its own `.after(5 minutes)` policy, so a reload more often than this
    /// only spins up the extension to redraw data nobody is waiting on.
    private static let widgetReloadInterval: TimeInterval = 300
    private var lastWidgetReload: Date?
    /// The clean keys the widget renders, so a clean finishing forces a reload
    /// even when the throttle has not elapsed.
    private var lastCleanKeysForWidget: [String]?

    /// Nil when this build has no App Group container.  `UserDefaults(suiteName:)`
    /// can still return an object in that case, and those writes never reach
    /// the widget, so they are not a reason to reload.
    private func sharedWidgetDefaults() -> UserDefaults? {
        guard FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupSuite) != nil else {
            return nil
        }
        return UserDefaults(suiteName: appGroupSuite)
    }

    private func removeWidgetData(from defaults: UserDefaults) -> Bool {
        var removedData = false
        let keys = ["last_snapshot", "clean_status", "last_clean_bytes", "last_clean_date"]
        for key in keys where defaults.object(forKey: key) != nil {
            defaults.removeObject(forKey: key)
            removedData = true
        }
        lastWidgetReload = nil
        lastCleanKeysForWidget = nil
        return removedData
    }

    private func clearWidgetData() {
        CloudResourceStore.shared.setBuiltInHosts([], replacingConnection: true)
        guard let defaults = sharedWidgetDefaults(), removeWidgetData(from: defaults) else { return }
        WidgetCenter.shared.reloadTimelines(ofKind: "HogHunterWidgets")
    }

    private func storeSnapshotForWidgets(_ fetched: CompanionSnapshot, replacingConnection: Bool = false) {
        // The payload changes on every poll (sampledAt plus live CPU and
        // memory), so comparing bytes cannot suppress the reload.  Write
        // every poll the container can actually hold, and rate limit the reload.
        let containerAvailable = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupSuite) != nil
        // This copy outlives the screen in a shared container, so server
        // internals stay out of it.  The widget gets only the server's state,
        // reading times and CPU and memory percentages (`widgetCopy`).
        let widgetSnapshot = fetched.widgetCopy()
        if !isDemoMode {
            CloudResourceStore.shared.setBuiltInHosts(CloudWidgetPairedAdapter.hosts(from: fetched),
                                                      replacingConnection: replacingConnection)
        }
        let data = try? CompanionJSON.encode(widgetSnapshot)
        guard let defaults = sharedWidgetDefaults() else { return }
        let removedOldData = replacingConnection && removeWidgetData(from: defaults)
        guard let data else {
            if removedOldData { WidgetCenter.shared.reloadTimelines(ofKind: "HogHunterWidgets") }
            return
        }
        defaults.set(data, forKey: "last_snapshot")
        let cleanKeys = [
            defaults.string(forKey: "clean_status") ?? "",
            defaults.string(forKey: "last_clean_bytes") ?? "",
            String(defaults.double(forKey: "last_clean_date")),
        ]
        let now = Date()
        let cleanChanged = cleanKeys != lastCleanKeysForWidget
        let dueForReload = lastWidgetReload.map { now.timeIntervalSince($0) >= Self.widgetReloadInterval } ?? true
        guard CleanLinkPolicy.shouldReloadWidget(
            appGroupContainerAvailable: containerAvailable,
            snapshotEncoded: true,
            cleanKeysChanged: cleanChanged,
            reloadDue: dueForReload
        ) else { return }
        lastWidgetReload = now
        lastCleanKeysForWidget = cleanKeys
        WidgetCenter.shared.reloadTimelines(ofKind: "HogHunterWidgets")
    }

    /// Counts the fetches the phone has made, so the newest snapshot is the
    /// one on screen and a slow older fetch cannot undo it.
    private var refreshGeneration: Int = 0
    /// When the on-screen snapshot last refreshed.  A failing poll leaves
    /// the old snapshot up; past 30s the status says Reconnecting instead.
    private(set) var lastSuccessfulRefresh = Date.distantPast
    /// When a throttled pairing/code try may be retried (429), if any.
    private(set) var codeRetryAvailableAt: Date?
    /// When a throttled server refresh may be retried (429), if any.
    private(set) var serverRefreshRetryAvailableAt: Date?
    /// When a throttled snapshot poll may be retried (429), if any.
    private(set) var snapshotRetryAvailableAt: Date?

    func codeRetryRemaining(now: Date = Date()) -> Int {
        CompanionFreshness.remainingSeconds(until: codeRetryAvailableAt, now: now)
    }

    func serverRefreshRetryRemaining(now: Date = Date()) -> Int {
        CompanionFreshness.remainingSeconds(until: serverRefreshRetryAvailableAt, now: now)
    }

    func snapshotRetryRemaining(now: Date = Date()) -> Int {
        CompanionFreshness.remainingSeconds(until: snapshotRetryAvailableAt, now: now)
    }

    private func noteCodeThrottled(_ error: Error) {
        guard case .throttled(let seconds) = error as? CompanionClientError, seconds > 0 else { return }
        codeRetryAvailableAt = Date().addingTimeInterval(TimeInterval(seconds))
    }

    func refresh() async {
        if isDemoMode {
            renewDemoServerIfNeeded()
            return
        }
        // A rejected manual credential needs a new pairing. Continuing to
        // send it while the form is open would use up the Mac's retry budget.
        guard !remotePairingRequired else { return }
        if case .code = phase { return }
        guard let saved, let endpoint = activeEndpoint(for: saved) else {
            if let saved {
                if CompanionReach.keepsManualHost(saved.remoteHost) {
                    phase = .offline
                    statusLine = "Check the address and port for \(saved.name), then reconnect."
                } else if didBrowse {
                    phase = .offline
                    statusLine = "Can't see \(saved.name) on this Wi-Fi."
                }
            }
            return
        }
        // Counts fetches, so a slower older fetch cannot write an older
        // snapshot over a newer one.
        refreshGeneration += 1
        let generation = refreshGeneration
        let connection = connectionID
        do {
            let fetched = try await Self.fetch(endpoint: endpoint, token: saved.token, useTLS: isUsingTLS(for: saved))
            // A newer fetch already brought a newer snapshot: this one is
            // older, so it does not go on screen.
            guard generation == refreshGeneration else { return }
            pairingDismissed = false
            codeFailure = nil
            adoptSnapshot(fetched)
            phase = .live
            statusLine = saved.remoteHost != nil ? "\(saved.name) (Remote)" : saved.name
            storeSnapshotForWidgets(fetched)
            Task { await upgradeToDeviceTokenIfNeeded() }
        } catch CompanionClientError.unauthorized {
            handleRejectedCredential(saved, connection: connection)
        } catch CompanionClientError.throttled(let seconds) {
            guard generation == refreshGeneration else { return }
            // Told to wait (429): the poll loop sleeps until then.  Not a
            // disconnect, so the status line keeps what it said.
            if seconds > 0 {
                snapshotRetryAvailableAt = Date().addingTimeInterval(TimeInterval(seconds))
            }
        } catch {
            guard generation == refreshGeneration else { return }
            if snapshot == nil {
                phase = .offline
                if let host = saved.remoteHost {
                    statusLine = "The Mac at \(host) did not answer.\u{00A0} Check Hog Hunter is open there with Share With iPhone on, and Tailscale is connected on both devices if you connect that way."
                } else {
                    statusLine = "The Mac did not answer."
                }
            } else if Date().timeIntervalSince(lastSuccessfulRefresh) > 30 {
                // Polls keep failing but an older snapshot is on screen: say
                // so, or the phone presents stale readings as live ones.  The
                // 30s grace covers transient Wi-Fi drops without flicker.
                statusLine = "\(saved.name) · Reconnecting…"
            }
        }
    }

    func handleRejectedCredential(_ rejected: SavedMac, connection: UUID) {
        guard connectionID == connection, saved == rejected, !isDemoMode else { return }
        invalidateConnectionData()
        clearWidgetData()
        // Keep the selected Mac if the person already opened pairing.
        if case .code = phase { return }
        if CompanionReach.keepsManualHost(rejected.remoteHost) {
            remotePairingRequired = true
            phase = .offline
        } else if pairingDismissed {
            // The user already cancelled this pairing attempt.  Polling must not reopen it.
            phase = .offline
            statusLine = "The code for \(rejected.name) no longer matches.\u{00A0} Reconnect to pair again."
        } else {
            codeError = CompanionToken.isDeviceToken(rejected.token)
                ? "This iPhone is no longer paired with the Mac.\u{00A0} Enter the code from Hog Hunter Settings to pair it again."
                : "The code no longer matches.\u{00A0} Enter the code from Hog Hunter Settings on your Mac."
            codeFailure = .unauthorized
            phase = .code(rejected.peerID)
        }
    }

    private var lastUpgradeAttempt = Date.distantPast
    private var macPredatesTokens = false

    /// A phone paired before per-phone tokens holds the shared code, which can
    /// only read.  Trade it for a token of its own, quietly, so quit, tame,
    /// clean and edit work again without pairing from scratch.  Tried at most
    /// once a minute, and not at all against a Mac that does not know tokens.
    private func upgradeToDeviceTokenIfNeeded() async {
        guard let current = saved,
              !isDemoMode,
              !macPredatesTokens,
              !CompanionToken.isDeviceToken(current.token),
              Date().timeIntervalSince(lastUpgradeAttempt) >= 60,
              let endpoint = activeEndpoint(for: current) else { return }
        lastUpgradeAttempt = Date()
        let connection = connectionID
        do {
            let token = try await CompanionConnection.enroll(endpoint: endpoint, code: current.token, deviceName: await Self.deviceName(), useTLS: isUsingTLS(for: current))
            // Pairing may have changed while the Mac answered.
            guard connection == connectionID, var latest = saved, latest == current else { return }
            latest.token = token
            saved = latest
            persistSaved()
        } catch CompanionClientError.tooOld {
            guard connection == connectionID else { return }
            macPredatesTokens = true
        } catch {
            // Wrong code, off the local network, throttled: stay as we are
            // and try again later.
        }
    }

    /// Triggers a safe Standard Clean on the connected Mac over the local network or Tailscale/Domain.
    func triggerRemoteClean() async {
        guard !isCleaning else { return }
        let connection = connectionID
        if isDemoMode {
            isCleaning = true
            cleanError = nil
            snapshot?.cleanProgress = CompanionCleanProgress(
                isCleaning: true,
                phase: "snapshot",
                progress: 0.15,
                statusText: "Saving a safety copy…",
                currentItem: nil,
                itemsCleaned: 0,
                totalItems: 28,
                bytesReclaimed: 0,
                formattedBytesReclaimed: "0 B",
                snapshotName: nil,
                error: nil
            )
            try? await Task.sleep(for: .milliseconds(800))
            guard connection == connectionID else { return }
            snapshot?.cleanProgress = CompanionCleanProgress(
                isCleaning: true,
                phase: "cleaning",
                progress: 0.55,
                statusText: "Cleaning User Caches…",
                currentItem: "com.apple.Safari",
                itemsCleaned: 15,
                totalItems: 28,
                bytesReclaimed: 2_100_000_000,
                formattedBytesReclaimed: "2.1 GB",
                snapshotName: nil,
                error: nil
            )
            try? await Task.sleep(for: .milliseconds(800))
            guard connection == connectionID else { return }
            let demoRes = CompanionCleanResponse(
                status: "success",
                bytesReclaimed: 4_200_000_000,
                formattedBytesReclaimed: "4.2 GB",
                itemsRemoved: 28,
                snapshotCreated: true,
                snapshotName: "com.apple.TimeMachine.2026-10-01-DemoSnapshot.local",
                tier: "standard"
            )
            snapshot?.cleanProgress = CompanionCleanProgress(
                isCleaning: false,
                phase: "completed",
                progress: 1.0,
                statusText: "Clean complete: Reclaimed 4.2 GB",
                currentItem: nil,
                itemsCleaned: 28,
                totalItems: 28,
                bytesReclaimed: 4_200_000_000,
                formattedBytesReclaimed: "4.2 GB",
                snapshotName: "com.apple.TimeMachine.2026-10-01-DemoSnapshot.local",
                error: nil
            )
            lastCleanResult = demoRes
            isCleaning = false
            return
        }
        // A deep link can reach this only after the person taps Run Safe
        // Clean.  Refuse here too when the Mac has not opted in, or when this
        // link is not one the Mac takes controls on.
        guard snapshot?.remoteCleanAllowed == true else {
            controlError = CleanLinkPolicy.cleanOffNote
            return
        }
        guard controlsReachable else {
            controlError = Self.controlNetworkNote
            return
        }
        guard let saved, let endpoint = activeEndpoint(for: saved) else { return }
        isCleaning = true
        cleanError = nil
        let defaults = sharedWidgetDefaults()
        defaults?.set("Cleaning…", forKey: "clean_status")

        // Start high-frequency polling during clean execution so progress updates are relayed smoothly
        let pollingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled, let self, self.connectionID == connection else { return }
                await self.refresh()
            }
        }

        defer {
            pollingTask.cancel()
            if connection == connectionID { isCleaning = false }
        }

        do {
            let res = try await CompanionConnection.triggerClean(endpoint: endpoint, token: saved.token, useTLS: isUsingTLS(for: saved))
            guard connection == connectionID else { return }
            lastCleanResult = res
            defaults?.set("Cleaned", forKey: "clean_status")
            defaults?.set(Date().timeIntervalSince1970, forKey: "last_clean_date")
            defaults?.set(res.formattedBytesReclaimed, forKey: "last_clean_bytes")
            // Final refresh to ensure completed clean state is captured
            await refresh()
        } catch CompanionClientError.unauthorized {
            handleRejectedCredential(saved, connection: connection)
        } catch CompanionClientError.forbidden(let reason) {
            guard connection == connectionID else { return }
            cleanError = reason
            defaults?.set("Clean not allowed", forKey: "clean_status")
        } catch CompanionClientError.rejected(let reason) {
            guard connection == connectionID else { return }
            // The Mac is already cleaning (409).  Its progress is on screen.
            cleanError = reason
            defaults?.set("Clean busy", forKey: "clean_status")
        } catch {
            guard connection == connectionID else { return }
            // The reply can be lost while the Mac keeps cleaning: the phone
            // slept, or the Wi-Fi blinked.  Look before calling it a failure.
            await refresh()
            guard connection == connectionID else { return }
            if snapshot?.cleanProgress?.isCleaning == true {
                cleanError = "Lost the connection while the Mac was cleaning.\u{00A0} It is still running; its progress shows here."
                defaults?.set("Cleaning…", forKey: "clean_status")
            } else {
                cleanError = "Could not finish the clean.\u{00A0} \(Self.describe(error))"
                defaults?.set("Clean failed", forKey: "clean_status")
            }
        }
    }

    private func startBrowser() {
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: CompanionService.type, domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.isDemoMode else { return }
                switch state {
                case .waiting:
                    self.statusLine = "Allow Local Network for Hog Hunter when this iPhone asks."
                case .failed:
                    self.statusLine = "Hog Hunter could not look for your Mac on this Wi-Fi."
                default:
                    break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            let found = Self.unique(results.compactMap(Self.mac(from:)))
            Task { @MainActor in
                guard let self else { return }
                self.didBrowse = true
                self.discovered = found
                self.noteDiscovery()
            }
        }
        browser.start(queue: .global(qos: .utility))
        self.browser = browser
    }

    private func noteDiscovery() {
        guard !isDemoMode else { return }
        if case .code = phase { return }
        if CompanionReach.keepsManualHost(saved?.remoteHost) { return }
        if phase == .live, saved != nil, discovered.contains(where: { $0.id == saved?.peerID }) {
            return
        }
        reconcile()
    }

    private func reconcile() {
        if saved == nil {
            phase = discovered.isEmpty ? .looking : .choose
            statusLine = discovered.isEmpty
                ? "Looking for Hog Hunter on this Wi-Fi."
                : "Pick the Mac you want to watch."
            return
        }
        if CompanionReach.keepsManualHost(saved?.remoteHost) { return }
        if discovered.contains(where: { $0.id == saved?.peerID }) {
            return
        }
        phase = .offline
        statusLine = "Can't see \(saved?.name ?? "your Mac") on this Wi-Fi."
    }

    /// The pairing token lives in the Keychain under the Mac's peer ID; the
    /// UserDefaults blob carries everything else.  A blob that still holds a
    /// token is a pre-Keychain install: the token moves to the Keychain on
    /// first read.  A blob with no token and nothing in the Keychain means
    /// the Keychain did not survive (a restore to a new device drops
    /// ThisDeviceOnly items), so the phone re-pairs instead of failing.
    private func loadSaved() -> SavedMac? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              var stored = try? JSONDecoder().decode(SavedMac.self, from: data) else { return nil }
        if let token = CompanionKeychain.readToken(peerID: stored.peerID), !token.isEmpty {
            stored.token = token
            return stored
        }
        // Pre-Keychain install: the blob still holds the token.  Move it
        // over; the strip of the blob copy happens below in start().
        guard !stored.token.isEmpty else { return nil }
        CompanionKeychain.writeToken(stored.token, peerID: stored.peerID)
        return stored
    }

    private func persistSaved() {
        guard var saved else { return }
        // The Keychain takes the token first.  When it accepts it, the blob
        // keeps everything but the token; when it refuses, the blob keeps
        // the token too, so a Keychain hiccup never logs the phone out.
        if CompanionKeychain.writeToken(saved.token, peerID: saved.peerID) {
            saved.token = ""
        }
        guard let data = try? JSONEncoder().encode(saved) else { return }
        UserDefaults.standard.set(data, forKey: defaultsKey)
    }

    nonisolated private static func unique(_ macs: [DiscoveredMac]) -> [DiscoveredMac] {
        var seen = Set<String>()
        return macs.filter { seen.insert($0.id).inserted }
    }

    nonisolated private static func mac(from result: NWBrowser.Result) -> DiscoveredMac? {
        var name = "Mac"
        if case let .service(serviceName, _, _, _) = result.endpoint {
            name = serviceName
        }
        var peerID = name
        if case let .bonjour(record) = result.metadata {
            if let id = record["id"], !id.isEmpty { peerID = id }
        }
        return DiscoveredMac(id: peerID, name: name, endpoint: result.endpoint)
    }

    /// Snapshot window for every poll and pairing fetch, stated once.  Longer
    /// than the connection's default snapshot limit, so a first paint over a
    /// slow Tailscale relay still lands instead of reading as "the Mac did
    /// not answer".  Passed through to the connection so both limits agree.
    private static let snapshotFetchTimeout: TimeInterval = 10

    private static func fetch(endpoint: NWEndpoint, token: String, useTLS: Bool? = nil) async throws -> CompanionSnapshot {
        try await withThrowingTaskGroup(of: CompanionSnapshot.self) { group in
            group.addTask {
                try await CompanionConnection.fetch(endpoint: endpoint, token: token, timeout: Self.snapshotFetchTimeout, useTLS: useTLS)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(Self.snapshotFetchTimeout))
                throw CompanionClientError.timedOut
            }
            guard let value = try await group.next() else {
                throw CompanionClientError.badResponse
            }
            group.cancelAll()
            return value
        }
    }

    static let sample = CompanionSnapshot(
        version: CompanionService.version,
        hostName: "This Mac",
        sampledAt: Date(timeIntervalSince1970: 1_758_000_000),
        hasBaseline: true,
        window: "Now",
        grouping: "Apps",
        cpuScale: "Per Core",
        pulse: CompanionPulse(
            cpuPercent: 37,
            cpuText: "37%",
            cpuCaption: "of all 10 cores",
            cpuSeverity: "calm",
            coreCount: 10,
            memoryPercent: 72,
            memoryText: "11.5 of 16 GB",
            memoryCaption: "Memory in use",
            swapText: "1.2 GB swapped",
            pressureText: "Pressure warning",
            pressureSeverity: "elevated",
            thermalState: "fair",
            batteryPercent: 88,
            isCharging: true,
            powerSource: "AC"
        ),
        rows: [
            CompanionRow(id: "chrome", name: "Google Chrome", detail: "6 processes", cpuText: "186%", memoryText: "2.4 GB", severity: "elevated", isApp: true, cpuPercent: 186.0, memoryBytes: 2_576_980_377, pid: 1042, canQuit: true, isTamed: false, isSleepBlocker: true, canTame: true),
            CompanionRow(id: "code", name: "Code", detail: "4 processes", cpuText: "92.0%", memoryText: "1.1 GB", severity: "calm", isApp: true, cpuPercent: 92.0, memoryBytes: 1_181_116_006, pid: 2104, canQuit: true, isTamed: false, isSleepBlocker: false, canTame: true),
            CompanionRow(id: "node", name: "node", detail: "pid 4182", cpuText: "310%", memoryText: "640 MB", severity: "hot", isApp: false, cpuPercent: 310.0, memoryBytes: 671_088_640, pid: 4182, canQuit: true, isTamed: true, isSleepBlocker: false, canTame: true),
        ],
        storage: CompanionStorageSummary(
            freeBytes: 120_000_000_000,
            totalBytes: 500_000_000_000,
            usedBytes: 380_000_000_000,
            freeText: "120 GB Free",
            totalText: "500 GB Total",
            usedText: "380 GB Used",
            usedPercent: 76.0,
            standardCleanableBytes: 4_200_000_000,
            standardCleanableText: "4.2 GB Cleanable",
            excludedCategories: ["Trash Bins"],
            excludedPathsCount: 2,
            categoryBreakdown: [
                CompanionStorageCategorySummary(id: "userCaches", title: "User Caches", description: "Application cache directories that can be safely rebuilt.", icon: "arrow.triangle.2.circlepath", isExcluded: false, isExtremeOnly: false),
                CompanionStorageCategorySummary(id: "logsAndDiagnostics", title: "Logs & Diagnostics", description: "Old log files, diagnostic reports, and crash dumps.", icon: "doc.text.magnifyingglass", isExcluded: false, isExtremeOnly: false),
                CompanionStorageCategorySummary(id: "trash", title: "Trash Bins", description: "Items sitting in the macOS Trash bin.", icon: "trash", isExcluded: true, isExtremeOnly: false),
                CompanionStorageCategorySummary(id: "developer", title: "Developer Junk", description: "Xcode DerivedData, Archives, iOS DeviceSupport, and package manager caches.", icon: "hammer", isExcluded: false, isExtremeOnly: false),
                CompanionStorageCategorySummary(id: "orphanedData", title: "Orphaned App Leftovers", description: "Support folders remaining from applications no longer installed.", icon: "app.dashed", isExcluded: false, isExtremeOnly: true),
                CompanionStorageCategorySummary(id: "aiArtifacts", title: "AI & Agent Junk", description: "Inactive AI agent session transcripts (>7 days) and temporary update downloads.", icon: "sparkles", isExcluded: false, isExtremeOnly: false),
                CompanionStorageCategorySummary(id: "localAIModels", title: "Local AI & LLM Models", description: "Downloaded LLM and model weights (.gguf, .safetensors, .bin) from Ollama, Hugging Face, LM Studio, and Whisper.", icon: "brain.head.profile", isExcluded: false, isExtremeOnly: true),
                CompanionStorageCategorySummary(id: "largeAndOldFiles", title: "Large & Old Files", description: "Files over 100 MB, or over 20 MB untouched for 6+ months.", icon: "clock.arrow.circlepath", isExcluded: false, isExtremeOnly: true)
            ],
            excludedPaths: [
                "/Users/jay/Code/HogHunter",
                "/Users/jay/Documents/CriticalArchive"
            ],
            drives: [
                CompanionDriveRow(id: "/", name: "Macintosh HD", path: "/", totalBytes: 500_000_000_000,
                                  availableBytes: 120_000_000_000, usedPercent: 76, severity: "warning"),
                CompanionDriveRow(id: "/Volumes/External", name: "External", path: "/Volumes/External",
                                  totalBytes: 1_000_000_000_000, availableBytes: 270_000_000_000,
                                  usedPercent: 73, severity: "normal", isLocal: false),
            ],
            categoryTotals: [
                CompanionStorageCategoryTotal(id: "applicationSupport", title: "Application Support", bytes: 18_400_000_000, text: "18.4 GB"),
                CompanionStorageCategoryTotal(id: "bundle", title: "App bundle", bytes: 12_100_000_000, text: "12.1 GB"),
                CompanionStorageCategoryTotal(id: "caches", title: "Caches", bytes: 6_300_000_000, text: "6.3 GB"),
                CompanionStorageCategoryTotal(id: "containers", title: "Containers", bytes: 3_900_000_000, text: "3.9 GB"),
                CompanionStorageCategoryTotal(id: "logs", title: "Logs", bytes: 820_000_000, text: "820 MB"),
            ],
            tempFileMinimumHours: 72
        ),
        network: [
            CompanionNetworkRow(
                id: "chrome",
                name: "Google Chrome",
                pid: 1042,
                establishedCount: 18,
                uniqueRemoteHosts: 8,
                sampleRemoteHosts: ["142.250.190.46:443", "151.101.1.69:443", "172.217.16.206:443"]
            ),
            CompanionNetworkRow(
                id: "slack",
                name: "Slack",
                pid: 1420,
                establishedCount: 6,
                uniqueRemoteHosts: 3,
                sampleRemoteHosts: ["54.230.97.10:443", "3.220.12.91:443"]
            )
        ],
        // Demo mode shows every control, the way a Mac with all opt-ins on does.
        remoteQuitAllowed: true,
        remoteCleanAllowed: true,
        remoteEditAllowed: true,
        bandwidth: CompanionBandwidth(
            isMeasured: true,
            downBytesPerSecond: 2_411_520,
            upBytesPerSecond: 183_296,
            downText: "2.3 MB/s",
            upText: "179 KB/s",
            nowFootnote: "Last 25 s",
            peakDownBytesPerSecond: 48_234_496,
            peakUpBytesPerSecond: 6_291_456,
            peakDownText: "46.0 MB/s",
            peakUpText: "6.0 MB/s",
            peakFootnote: "Sampled 23h 41m",
            peakHelp: "The fastest sustained rate in the last 24 hours, reached at 2:14 AM."
        ),
        cpuHistory: [22, 24, 31, 28, 35, 42, 57, 61, 48, 39, 36, 33, 38, 44, 52, 66, 71, 58, 49, 41, 37, 35, 34, 38, 36, 35, 37, 39, 38, 37],
        settings: CompanionSettingsSummary(
            refreshInterval: 5,
            alertsEnabled: true,
            alertThresholdPercent: 300,
            alertSustainedMinutes: 5,
            webhookConfigured: true,
            webhookHost: "hooks.example.com",
            webhookStatus: "Delivered (200) at 9:41:07 AM",
            notificationsDenied: false,
            launchesAtLogin: true
        ),
        remoteMaintainAllowed: true,
        // Relative to launch, so the sample reads "3 hours ago", not a year ago.
        maintain: sampleMaintain(now: Date()),
        remoteServerStatusAllowed: true,
        server: sampleServer(now: Date()),
        flaggedIssues: [
            CompanionFlaggedIssue(
                id: "server.disk.extra.warning",
                title: "Server Fleet Extra Filling Up",
                message: "86% used on /mnt/fleet-extra.",
                priority: 2,
                priorityText: "Warning",
                host: CompanionFlaggedIssue.serverHost,
                category: "Storage"
            ),
        ],
        flaggedIssuesCoverServer: true,
        remoteServerControlAllowed: true
    )

    /// A busy but healthy server, for the sample snapshot and Demo Mode.  The
    /// names are made up: this data can end up in a store screenshot.
    private static let sampleMaintenanceTargetID = UUID()

    static func sampleServer(now: Date) -> CompanionServerStatus {
        let reading = now.addingTimeInterval(-90)
        return CompanionServerStatus(
            state: CompanionServerState.ok.rawValue,
            host: "web-01",
            generatedAt: reading,
            fetchedAt: now.addingTimeInterval(-20),
            headline: CompanionServerHeadline(
                host: "web-01",
                cpuText: "38%",
                cpuSeverity: "calm",
                memoryText: "71%",
                memorySeverity: "calm",
                diskText: "61% used",
                diskSeverity: "calm",
                extraDiskText: "86% used",
                extraDiskSeverity: "elevated"
            ),
            cpu: CompanionServerCPU(
                percent: 38.4,
                percentText: "38.4%",
                severity: "calm",
                cores: 8,
                loadText: "2.41",
                history: [24, 27, 31, 29, 36, 44, 52, 48, 41, 37, 33, 30, 34, 39, 46, 51, 43, 38, 36, 35, 38, 40, 37, 38]
            ),
            memory: CompanionServerMeter(percent: 71, percentText: "71%", detail: "22.7 GB used · 32.0 GB total", severity: "calm"),
            swap: CompanionServerMeter(percent: 12, percentText: "12%", detail: "491 MB of 4.0 GB swapped", severity: "calm"),
            pressure: CompanionServerPressure(
                sampledAt: reading,
                durationSeconds: 2,
                swapInText: "0 KB/s",
                swapOutText: "12 KB/s",
                memoryStallsText: "0.2%"
            ),
            devices: [
                CompanionServerDevice(id: "root", title: "Disk (/)", mount: "/", freeText: "117 GB", totalText: "300 GB", usedPercent: 61, usedText: "61% used", severity: "calm"),
                CompanionServerDevice(id: "fleet_extra", title: "Fleet Extra (/mnt/fleet-extra)", mount: "/mnt/fleet-extra", freeText: "143 GB", totalText: "1024 GB", usedPercent: 86, usedText: "86% used", severity: "elevated"),
                // A device whose size the server does not report: free space and a dash.
                CompanionServerDevice(id: "tmp", title: "Tmpfs (/tmp)", mount: "/tmp", freeText: "15.2 GB", note: "Memory-backed, so the server does not report its size."),
            ],
            databases: [
                CompanionServerSizeRow(id: "orders", name: "Orders", bytesText: "18.4 GB", changeText: "↑1.2%", changePercent: 1.2),
                CompanionServerSizeRow(id: "analytics", name: "Analytics", bytesText: "6.7 GB", changeText: "~0%", changePercent: 0),
                // New this week, so there is no day of history to compare with.
                CompanionServerSizeRow(id: "sessions", name: "Sessions", bytesText: "412 MB"),
            ],
            directories: [
                CompanionServerSizeRow(id: "/var/lib/docker", name: "/var/lib/docker", bytesText: "84.1 GB", changeText: "↑3.4%", changePercent: 3.4),
                CompanionServerSizeRow(id: "/var/log", name: "/var/log", bytesText: "2.3 GB", changeText: "↓-8.1%", changePercent: -8.1),
            ],
            storageDiagnostics: CompanionServerStorageDiagnostics(
                sampledAt: reading,
                durationSeconds: 3,
                categoriesComplete: true,
                categories: [
                    CompanionServerStorageCategory(id: "images", title: "Images", sizeText: "41.6 GB", reclaimableText: "12.2 GB"),
                    CompanionServerStorageCategory(id: "build_cache", title: "Build Cache", sizeText: "9.8 GB", reclaimableText: "9.8 GB"),
                    CompanionServerStorageCategory(id: "volumes", title: "Volumes", sizeText: "27.3 GB", reclaimableText: "1.1 GB"),
                ],
                usesContainerd: false
            ),
            tools: [
                CompanionServerTool(id: "docker", name: "Docker", state: "running", stateText: "Running", count: 1),
                CompanionServerTool(id: "postgres", name: "Postgres", state: "running", stateText: "Running", count: 4),
                CompanionServerTool(id: "backup", name: "Backups", state: "unknown", stateText: "Unknown", count: 0, reason: "The backup log is not readable by the collector."),
            ],
            processes: [
                CompanionServerProcess(id: "a1f0c2d4e6b81735", name: "postgres", owner: "postgres", container: "orders-db", cpuText: "118%", memoryText: "6.2 GB", cpuPercent: 118, memoryBytes: 6_657_199_309, swapText: "120 MB", isTamed: false, actions: ["quit", "forceQuit", "tame", "sample"]),
                CompanionServerProcess(id: "b2e1d3c5f7a92846", name: "node", owner: "app", container: "storefront-api", cpuText: "64%", memoryText: "8.0 GB", cpuPercent: 64, memoryBytes: 8_589_934_592, isTamed: false, actions: ["quit", "forceQuit", "tame", "sample"]),
                CompanionServerProcess(id: "c3d2e4b6a8f03957", name: "ffmpeg", owner: "media", cpuText: "42%", memoryText: "880 MB", cpuPercent: 42, memoryBytes: 922_746_880, isTamed: true, actions: ["quit", "forceQuit", "untame", "sample"]),
                CompanionServerProcess(id: "d4c3f5a7b9e14a68", name: "dockerd", owner: "root", cpuText: "6%", memoryText: "512 MB", cpuPercent: 6, memoryBytes: 536_870_912, isTamed: false, protectionReason: "Host infrastructure", actions: []),
            ],
            processCount: 4,
            workloads: [
                CompanionServerWorkload(id: "e5b4a6f8c0d25b79", name: "Storefront API", type: "application", status: "running", isHealthy: true, cpuText: "64%", memoryText: "8.0 GB", actions: ["stop", "restart"]),
                CompanionServerWorkload(id: "f6a5b7c9d1e36c80", name: "Orders Database", type: "database", status: "running", isHealthy: true, cpuText: "118%", memoryText: "6.2 GB", protectionReason: "Protected database", actions: []),
                CompanionServerWorkload(id: "07f6c8dae2f47d91", name: "Nightly Reports", type: "service", status: "exited", isHealthy: false, actions: ["restart"]),
            ],
            maintenanceTargetID: sampleMaintenanceTargetID
        )
    }

    /// A healthy Maintain whose last full run ended `endedSecondsAgo`
    /// before `now`, for the sample snapshot and Demo Mode.
    static func sampleMaintain(now: Date, endedSecondsAgo: TimeInterval = 3 * 3600) -> CompanionMaintainStatus {
        let ended = now.addingTimeInterval(-endedSecondsAgo)
        return CompanionMaintainStatus(
            health: "healthy",
            displayHealth: "On schedule",
            launchdLoaded: true,
            isRunning: false,
            lastFullRunAt: ended,
            nextFullRunAt: ended.addingTimeInterval(24 * 3600),
            lastRunBytesFreed: 3_400_000_000,
            lastRunEndedAt: ended,
            lastRunTrigger: "full",
            steps: [
                CompanionMaintainStep(stepId: "resource_sample", title: "Check disk and memory", statusLabel: "Done", reason: "Disk 76% used.\u{00A0} Memory pressure normal.", bytesFreed: 0),
                CompanionMaintainStep(stepId: "hoghunter_reclaim", title: "Hog Hunter disk reclaim", statusLabel: "Done", reason: "Standard clean reclaimed 1.1 GB.", bytesFreed: 1_100_000_000),
                CompanionMaintainStep(stepId: "janitor_worktree_retire", title: "Retire old merged git worktrees", statusLabel: "Done", reason: "Retired 2 merged worktrees.", bytesFreed: 1_900_000_000),
                CompanionMaintainStep(stepId: "janitor_cache_reclaim", title: "Reclaim caches when disk is low", statusLabel: "Skipped", reason: "The disk has plenty of free space.", bytesFreed: 0),
                CompanionMaintainStep(stepId: "pm2_logs", title: "Cap oversized PM2 logs", statusLabel: "Done", reason: "No log is over the limit.", bytesFreed: 0),
                CompanionMaintainStep(stepId: "npm_cache", title: "Trim npm download cache", statusLabel: "Done", reason: "Trimmed the download cache.", bytesFreed: 400_000_000),
                CompanionMaintainStep(stepId: "xcode_derived_data", title: "Clear Xcode build cache", statusLabel: "Skipped", reason: "Xcode is open.", bytesFreed: 0),
                CompanionMaintainStep(stepId: "simctl_delete_unavailable", title: "Remove unavailable Simulator runtimes", statusLabel: "Done", reason: "Nothing to remove.", bytesFreed: 0),
                CompanionMaintainStep(stepId: "coolify_remote", title: "Remote server maintenance", statusLabel: "Skipped", reason: "No remote servers are set up.", bytesFreed: 0),
            ],
            recentRuns: sampleRecentRuns(ended: ended),
            watch: sampleWatch(now: now),
            stepSettings: [
                CompanionMaintainStepSetting(stepId: "resource_sample", title: "Check Disk and Memory", isEnabled: true),
                CompanionMaintainStepSetting(stepId: "hoghunter_reclaim", title: "Hog Hunter Disk Reclaim", isEnabled: true),
                CompanionMaintainStepSetting(stepId: "janitor_worktree_retire", title: "Retire Old Merged Git Worktrees", isEnabled: true),
                CompanionMaintainStepSetting(stepId: "janitor_cache_reclaim", title: "Reclaim Caches Under Low Disk", isEnabled: true),
                CompanionMaintainStepSetting(stepId: "pm2_logs", title: "Cap Oversized PM2 Logs", isEnabled: true),
                CompanionMaintainStepSetting(stepId: "npm_cache", title: "Trim npm Download Cache", isEnabled: false),
                CompanionMaintainStepSetting(stepId: "coolify_remote", title: "Remote Server Maintenance", isEnabled: false, isRemoteServer: true),
            ],
            tuning: CompanionMaintainTuning(lowFreeGiB: 80, worktreeRetireMinDays: 7, pm2LogsCapMB: 50),
            customScripts: [
                CompanionMaintainScript(name: "prune-docker.sh", isEnabled: true, mode: "owned", scope: "local"),
                CompanionMaintainScript(name: "Hog Hunter Maintenance", isEnabled: true, mode: "observed", scope: "local"),
            ],
            automaticCleanup: CompanionAutomaticCleanupStatus(
                observedAt: now, isEnabled: true, isRunning: false, isWaiting: false,
                intervalHours: 24, nextCheckAt: now.addingTimeInterval(3600),
                lastRunEndedAt: now.addingTimeInterval(-86400)
            )
        )
    }

    /// The five minute checks as the Mac sums them up: the last one two
    /// minutes ago, and as many today as a five minute clock gives by now.
    private static func sampleWatch(now: Date) -> CompanionMaintainWatch {
        let sinceMidnight = now.timeIntervalSince(Calendar.current.startOfDay(for: now))
        return CompanionMaintainWatch(
            lastCheckAt: now.addingTimeInterval(-120),
            checksToday: max(1, Int(sinceMidnight / 300))
        )
    }

    /// Newest first, the way the Mac lists them: cleaning runs only.  The full
    /// run, then three earlier janitor runs: one that worked on only part of
    /// its steps (partial, exit 0), one that failed, and one that freed space.
    private static func sampleRecentRuns(ended: Date) -> [CompanionMaintainRun] {
        func run(_ id: String, _ trigger: String, endedAt: Date, freed: Int = 0, exitCode: Int = 0, seconds: Int = 0, outcome: String = "ok") -> CompanionMaintainRun {
            CompanionMaintainRun(runId: id, trigger: trigger, endedAt: endedAt, bytesFreed: freed, exitCode: exitCode, durationSeconds: seconds, outcome: outcome)
        }
        return [
            run("sample-full", "full", endedAt: ended, freed: 3_400_000_000, seconds: 412),
            run("sample-janitor-partial", "janitor", endedAt: ended.addingTimeInterval(-1_800), freed: 90_000_000, seconds: 95, outcome: "partial"),
            run("sample-janitor-failed", "janitor", endedAt: ended.addingTimeInterval(-3_600), exitCode: 1, seconds: 12, outcome: "failed"),
            run("sample-janitor", "janitor", endedAt: ended.addingTimeInterval(-5_400), freed: 220_000_000, seconds: 71),
        ]
    }
}
