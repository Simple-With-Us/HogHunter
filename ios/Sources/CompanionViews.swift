import SwiftUI
import UIKit

/// The phone's four tabs.  Overview judges every machine, Mac and Server
/// are the two machines as peers, and Upkeep holds the jobs that change
/// the Mac (Disk Cleaner and Maintenance).  A host is never one segment
/// among features: the old six-way picker (Overview, Activity, Storage,
/// Maintain, Network, Server) mixed the two axes the Mac keeps apart
/// (`HostScope` crossed with `PanelTab` in HogHunterPanel.swift), which
/// left Server as the smallest segment and Overview talking only about
/// the Mac.
enum CompanionTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case mac = "Mac"
    case server = "Server"
    case upkeep = "Upkeep"
    var id: String { rawValue }

    /// The Mac and Server symbols identify their host tabs.
    var symbol: String {
        switch self {
        case .overview: return "house"
        case .mac: return "laptopcomputer"
        case .server: return "server.rack"
        case .upkeep: return "wrench.and.screwdriver"
        }
    }
}

/// The Mac tab's three panes: the Mac window's Activity, Storage and
/// Network tabs, scoped to the Mac now that the tab itself names the host.
enum CompanionMacPane: String, CaseIterable, Identifiable {
    case activity = "Activity"
    case storage = "Storage"
    case network = "Network"
    var id: String { rawValue }
}

/// The viewing half of the Mac's Storage tab: Installed Apps and Drives &
/// Folders, shortened so the segmented picker fits.  The Mac's third
/// Storage pane, Disk Cleaner, changes the Mac rather than describing it,
/// so it lives on the Upkeep tab beside Maintenance.
enum CompanionStorageSubTab: String, CaseIterable, Identifiable {
    case apps = "Apps"
    case drives = "Drives"
    var id: String { rawValue }
}

enum CompanionSort: String, CaseIterable, Identifiable {
    case cpu = "CPU %"
    case memory = "Memory"
    var id: String { rawValue }

    /// The name the Mac uses for this sort.  The Mac takes "CPU" or "Memory",
    /// so the phone sends that and not its own label.
    var macValue: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        }
    }

    /// The sort the Mac reports, as one of the phone's own choices.  Nil when
    /// the Mac named a sort this app does not know.
    init?(macValue: String) {
        switch macValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "cpu": self = .cpu
        case "memory": self = .memory
        default: return nil
        }
    }
}

enum CompanionNetworkSort: String, CaseIterable, Identifiable {
    case connections = "Active"
    case hosts = "Hosts"
    var id: String { rawValue }
}

enum CompanionAppStorageSort: String, CaseIterable, Identifiable {
    case total = "Total Size"
    case hidden = "Hidden Clutter"
    case bundle = "App Bundle"
    var id: String { rawValue }
}

/// Live read of the iPhone's own storage volume, used by the iOS Storage
/// tab alongside the existing Mac-disk section.  Pulls once via
/// `URL.resourceValues(forKeys:)`, which works inside the iOS sandbox without
/// any extra entitlement because `/` is the app's own sandbox root.
struct iPhoneStorageSummary: Equatable {
    var name: String
    var totalBytes: UInt64
    var freeBytes: UInt64
    var usedPercent: Double
    var usedText: String
    var freeText: String
}

enum iPhoneStorage {
    /// Reads the current iPhone storage summary, or nil if the kernel
    /// cannot answer (very rare on iOS, but the sim can return nil values).
    static func summary() -> iPhoneStorageSummary? {
        let url = URL(fileURLWithPath: "/")
        let keys: Set<URLResourceKey> = [
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey,
            .volumeLocalizedNameKey
        ]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        // iOS gives back Int64 for capacity values; promote to UInt64 here
        // so the call site can do math without overflow concerns.
        guard let totalInt = values.volumeTotalCapacity else { return nil }
        guard let freeInt = values.volumeAvailableCapacity else { return nil }
        let totalBytes = UInt64(max(0, totalInt))
        let freeBytes = UInt64(max(0, freeInt))
        guard freeBytes <= totalBytes, totalBytes > 0 else { return nil }
        let used = totalBytes - freeBytes
        let usedPercent = totalBytes > 0 ? (Double(used) / Double(totalBytes)) * 100 : 0
        return iPhoneStorageSummary(
            name: values.volumeLocalizedName ?? "iPhone Storage",
            totalBytes: totalBytes,
            freeBytes: freeBytes,
            usedPercent: usedPercent,
            usedText: iPhoneStorage.format(bytes: used),
            freeText: iPhoneStorage.format(bytes: freeBytes)
        )
    }

    /// Locale-pinned binary units, matching the Mac pane's HogFormat.memory so
    /// "1.5 GB" reads the same on both sides regardless of region.
    static func format(bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        let mb = Double(bytes) / 1_048_576
        let kb = Double(bytes) / 1024
        let posix = Locale(identifier: "en_US_POSIX")
        if mb >= 1023.5 { return String(format: "%.1f GB", locale: posix, gb) }
        if kb >= 1023.5 { return String(format: "%.0f MB", locale: posix, mb) }
        return String(format: "%.0f KB", locale: posix, kb)
    }
}

enum UsageParser {
    static func parseCPU(_ text: String) -> Double {
        let digits = text.filter { $0.isNumber || $0 == "." }
        return Double(digits) ?? 0.0
    }

    static func parseMemoryBytes(_ text: String) -> UInt64 {
        let upper = text.uppercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let numPart = upper.filter { $0.isNumber || $0 == "." }
        guard let val = Double(numPart) else { return 0 }
        if upper.contains("TB") {
            return UInt64(val * 1_099_511_627_776)
        } else if upper.contains("GB") {
            return UInt64(val * 1_073_741_824)
        } else if upper.contains("MB") {
            return UInt64(val * 1_048_576)
        } else if upper.contains("KB") {
            return UInt64(val * 1_024)
        } else {
            return UInt64(val)
        }
    }
}

extension CompanionRow {
    var sortCPU: Double {
        cpuPercent ?? UsageParser.parseCPU(cpuText)
    }

    var sortMemory: UInt64 {
        memoryBytes ?? UsageParser.parseMemoryBytes(memoryText)
    }
}

/// A short status label.  System orange, green, and purple fail WCAG AA as
/// small text, so the ink and the fill stay above 4.5:1 in light and dark.
struct StatusChip: View {
    enum Tone { case neutral, caution, notice }

    let text: String
    var tone: Tone = .neutral

    var body: some View {
        Text(text)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Self.ink(tone))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(Self.wash(tone)))
    }

    private static func ink(_ tone: Tone) -> Color { color(tone, text: true) }
    private static func wash(_ tone: Tone) -> Color { color(tone, text: false) }

    private static func color(_ tone: Tone, text: Bool) -> Color {
        let pair = pairs(tone, text: text)
        return Color(uiColor: UIColor { traits in
            let rgb = traits.userInterfaceStyle == .dark ? pair.dark : pair.light
            return UIColor(red: rgb.0, green: rgb.1, blue: rgb.2, alpha: 1)
        })
    }

    private static func pairs(_ tone: Tone, text: Bool) -> (light: (CGFloat, CGFloat, CGFloat), dark: (CGFloat, CGFloat, CGFloat)) {
        switch (tone, text) {
        case (.neutral, true): return ((0.04, 0.24, 0.51), (0.77, 0.87, 1.0))
        case (.neutral, false): return ((0.89, 0.93, 0.98), (0.06, 0.14, 0.24))
        case (.caution, true): return ((0.45, 0.24, 0.0), (1.0, 0.86, 0.62))
        case (.caution, false): return ((1.0, 0.93, 0.82), (0.28, 0.18, 0.08))
        case (.notice, true): return ((0.0, 0.36, 0.16), (0.72, 0.94, 0.78))
        case (.notice, false): return ((0.85, 0.95, 0.89), (0.05, 0.16, 0.09))
        }
    }
}

struct CompanionRootView: View {
    @Bindable var model: CompanionModel
    @State private var cloudConsumer = UUID()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Hog Hunter")
                .navigationBarTitleDisplayMode(.inline)
                .navigationDestination(isPresented: $model.showingCloudResources) {
                    CloudResourceList(store: .shared).navigationTitle("Cloud Resources")
                }
                .toolbar {
                    if !model.isDemoMode {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button { model.showingCloudResources = true } label: {
                                Label("Cloud Resources", systemImage: "server.rack")
                                    .labelStyle(.iconOnly)
                            }
                            .accessibilityLabel("Cloud Resources")
                        }
                    }
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            Button("Connect Remotely", systemImage: "network", action: model.presentRemoteConnect)
                            if model.saved != nil {
                                Button("Forget Mac…", systemImage: "link.badge.minus", role: .destructive) {
                                    model.showForgetConfirm = true
                                }
                            }
                        } label: {
                            Label("Mac Connection", systemImage: "network.badge.shield.half.filled")
                                .labelStyle(.iconOnly)
                        }
                        .accessibilityLabel("Mac Connection")
                    }
                }
        }
        .onAppear {
            model.start()
            updateCloudPolling(scenePhase)
        }
        .onDisappear { CloudResourceStore.shared.stop(cloudConsumer) }
        .onChange(of: model.isDemoMode) { _, _ in updateCloudPolling(scenePhase) }
        .onChange(of: scenePhase) { _, phase in
            updateCloudPolling(phase)
            // Returning to the foreground re-polls at once, so the age on
            // screen is not the age when the app was last left.
            if phase == .active, case .live = model.phase {
                Task { await model.refresh() }
            }
        }
        .alert("Forget \(model.saved?.name ?? "This Mac")?", isPresented: $model.showForgetConfirm) {
            Button("Forget Mac", role: .destructive) { model.forget() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This iPhone will stop showing it until you pair again.")
        }
        .sheet(isPresented: codePresented) {
            CodeEntryView(model: model)
                .presentationDetents(dynamicTypeSize.isAccessibilitySize ? [.large] : [.medium, .large])
        }
        .sheet(isPresented: remotePresented) {
            RemoteConnectSheet(model: model)
                .presentationDetents([.medium, .large])
        }
    }

    private func updateCloudPolling(_ phase: ScenePhase) {
        if phase == .active, !model.isDemoMode { CloudResourceStore.shared.start(cloudConsumer) }
        else { CloudResourceStore.shared.stop(cloudConsumer) }
    }

    private var remotePresented: Binding<Bool> {
        Binding(
            get: { model.isRemoteSheetPresented },
            set: { if !$0, model.isRemoteSheetPresented { model.cancelRemoteConnect() } }
        )
    }

    private var codePresented: Binding<Bool> {
        Binding(
            get: { if case .code = model.phase { return true } else { return false } },
            set: { if !$0 { model.cancelCode() } }
        )
    }

    @ViewBuilder
    private var content: some View {
        if ProcessInfo.processInfo.arguments.contains("-HogHunterCloudWidgetPreview") {
            ScrollView {
                VStack(spacing: 16) {
                    CloudResourceWidgetView(entry: .preview(.now, single: true), single: true, previewFamily: .systemSmall)
                        .padding(12).frame(width: 160, height: 160)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
                    CloudResourceWidgetView(entry: .preview(.now, single: true), single: true, previewFamily: .systemMedium)
                        .padding(12).frame(width: 330, height: 160)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
                    CloudResourceWidgetView(entry: .preview(.now, single: false, overflow: true), single: false, previewFamily: .systemLarge)
                        .padding(12).frame(width: 330, height: 330)
                        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 18))
                }
                .padding()
            }
        } else if ProcessInfo.processInfo.arguments.contains("-HogHunterWidgetPreview") {
            WidgetScreenshotHost()
        } else {
            phaseContent
        }
    }

    @ViewBuilder
    private var phaseContent: some View {
        switch model.phase {
        case .live:
            if let snapshot = model.snapshot {
                DashboardView(snapshot: snapshot, model: model)
            } else {
                StatusPage(
                    title: "Waiting for Your Mac",
                    message: "Hog Hunter is connected and waiting for the next reading from your Mac."
                )
            }
        case .choose:
            MacListView(model: model)
        case .offline:
            StatusPage(
                title: model.remotePairingRequired ? "Pair Your Mac Again" : "Mac Offline or Not Found",
                message: model.remotePairingRequired
                    ? "Use the current pairing code from Hog Hunter Settings, or approve this iPhone on the Mac."
                    : offlineDetail(status: model.statusLine),
                isOnWiFi: model.isOnWiFi,
                remoteConnectTitle: model.remotePairingRequired ? "Reconnect by Address…" : "Connect by Tailscale or Address…",
                onRemoteConnect: model.presentRemoteConnect,
                onDemoMode: {
                    model.enterDemoMode()
                }
            )
        case .looking, .code:
            StatusPage(
                title: "Looking for Your Mac",
                message: "Open Hog Hunter on your Mac, then turn on Share With iPhone in Settings.\u{00A0} Both devices need the same Wi-Fi, or Tailscale.\u{00A0} Away from Wi-Fi?\u{00A0} Enter your Mac's Tailscale name or address.",
                isOnWiFi: model.isOnWiFi,
                onRemoteConnect: model.presentRemoteConnect,
                onDemoMode: {
                    model.enterDemoMode()
                }
            )
        }
    }

    /// Joins the status line to the recovery note.  A finished sentence gets
    /// the no-break gap; a name such as "MacBook (Remote)" gets one space.
    private func offlineDetail(status: String) -> String {
        let follow = "Hog Hunter shares while the Mac app is open and Share With iPhone is on.\u{00A0} Away from Wi-Fi?\u{00A0} Connect with Tailscale or your Mac's address."
        let lead = status.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !lead.isEmpty else { return follow }
        if let last = lead.last, ".!?".contains(last) {
            return lead + "\u{00A0} " + follow
        }
        return lead + " " + follow
    }
}

/// Renders the real widget views for `xcrun simctl io … screenshot`.
/// Launch argument only.  The home-screen widget is the same SwiftUI.
/// `-HogHunterWidgetServer` and `-HogHunterWidgetMac` render that host
/// focus, `-HogHunterWidgetRankMemory` and `-HogHunterWidgetNoClean`
/// render those options, and `-HogHunterWidgetLarge` renders the large
/// size alone so its bottom row sits inside one capture.
private struct WidgetScreenshotHost: View {
    private let entry: HogHunterWidgetEntry = {
        let arguments = ProcessInfo.processInfo.arguments
        let focus: HostFocus = arguments.contains("-HogHunterWidgetServer") ? .server
            : arguments.contains("-HogHunterWidgetMac") ? .mac : .both
        return Provider.sampleEntry(
            focus: focus,
            busyRank: arguments.contains("-HogHunterWidgetRankMemory") ? .memory : .cpu,
            showClean: !arguments.contains("-HogHunterWidgetNoClean")
        )
    }()
    private let largeOnly = ProcessInfo.processInfo.arguments.contains("-HogHunterWidgetLarge")

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text("Hog Hunter Widget")
                    .font(.headline)
                if largeOnly {
                    HogHunterLargeWidgetView(entry: entry)
                        .frame(maxWidth: .infinity)
                        .frame(height: 380)
                } else {
                    HogHunterSmallWidgetView(entry: entry)
                        .frame(width: 170, height: 170)
                    HogHunterMediumWidgetView(entry: entry)
                        .frame(maxWidth: .infinity)
                        .frame(height: 170)
                    HogHunterLargeWidgetView(entry: entry)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding()
        }
    }
}

private struct StatusPage: View {
    let title: String
    let message: String
    var isOnWiFi: Bool = true
    var remoteConnectTitle = "Connect by Tailscale or Address…"
    var onRemoteConnect: (() -> Void)? = nil
    var onDemoMode: (() -> Void)? = nil

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                statusContent
                    .padding(28)
                    .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
        }
        .background(Color(.systemBackground))
    }

    private var statusContent: some View {
        VStack(spacing: 16) {
            Image(systemName: "desktopcomputer")
                .font(.largeTitle)
                .foregroundStyle(Color.accentColor)
                .accessibilityHidden(true)
            Text(title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            Text(message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)

            if !isOnWiFi, onRemoteConnect != nil {
                VStack(spacing: 6) {
                    Label("This iPhone is not on Wi-Fi", systemImage: "wifi.slash")
                        .font(.subheadline.weight(.semibold))
                    Text("Do you use Tailscale or another route to your Mac?\u{00A0} Connect by address on port \(CompanionModel.defaultPort).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(.secondarySystemBackground)))
            }

            if onRemoteConnect != nil || onDemoMode != nil {
                VStack(spacing: 10) {
                    if let onRemoteConnect {
                        Button(action: onRemoteConnect) {
                            Label(remoteConnectTitle, systemImage: "network")
                                .font(.subheadline.weight(.semibold))
                        }
                        .buttonStyle(.borderedProminent)
                    }

                    if let onDemoMode {
                        Button(action: onDemoMode) {
                            Label("Preview Sample Data", systemImage: "sparkles")
                                .font(.subheadline.weight(.medium))
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(.top, 4)
            }
        }
    }
}

private struct MacListView: View {
    @Bindable var model: CompanionModel

    var body: some View {
        List {
            Section("Nearby Macs") {
                ForEach(model.discovered) { mac in
                    Button {
                        model.select(mac)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(mac.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text("Share With iPhone is on")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Section {
                Button(action: model.presentRemoteConnect) {
                    Label("Connect by Tailscale or Address…", systemImage: "network")
                }
            }
        }
        .overlay {
            if model.discovered.isEmpty {
                StatusPage(
                    title: "Looking for Your Mac",
                    message: "Open Hog Hunter on your Mac, then turn on Share With iPhone in Settings.",
                    isOnWiFi: model.isOnWiFi,
                    onRemoteConnect: model.presentRemoteConnect,
                    onDemoMode: {
                        model.enterDemoMode()
                    }
                )
            }
        }
    }
}

private struct CodeEntryView: View {
    @Bindable var model: CompanionModel
    @FocusState private var focused: Bool

    var body: some View {
        NavigationStack {
            Form {
                Section("Pairing Code") {
                    TextField("Code", text: $model.codeDraft)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.title3, design: .monospaced))
                        .focused($focused)
                        .disabled(model.isPairingNearby)
                    Text("Type the code shown in Hog Hunter Settings > iPhone on your Mac.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Section {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        Button {
                            focused = false
                            model.requestApproval()
                        } label: {
                            HStack {
                                Label(model.isWaitingForApproval ? "Check Your Mac and Click Allow" : "Ask Mac to Approve Instead", systemImage: "desktopcomputer")
                                Spacer()
                                if model.isWaitingForApproval { ProgressView() }
                            }
                        }
                        .disabled(model.isPairingNearby || model.codeRetryRemaining(now: context.date) > 0)
                    }
                } footer: {
                    Text("No code needed.\u{00A0} Your Mac shows an alert where you allow this iPhone and choose whether it can quit apps or run the disk cleaner.\u{00A0} Quit, tame, and clean work only on the same network or over Tailscale.")
                }
                if let codeError = model.codeError {
                    Section {
                        Text(codeError)
                            .foregroundStyle(.red)
                    }
                }
                TimelineView(.periodic(from: Date(), by: 1)) { context in
                    if let countdown = CompanionFreshness.countdownText(remainingSeconds: model.codeRetryRemaining(now: context.date)) {
                        Section {
                            Label(countdown, systemImage: "clock")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if model.isSubmittingCode {
                    Section {
                        HStack { ProgressView(); Text("Pairing…").font(.footnote).foregroundStyle(.secondary) }
                    }
                }
            }
            .navigationTitle("Pair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { model.cancelCode() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        Button("Pair", action: model.submitCode)
                            .disabled(model.isPairingNearby || model.codeRetryRemaining(now: context.date) > 0)
                    }
                }
            }
            .onAppear { focused = true }
        }
    }
}

/// The result of one Sample for 3 Seconds, held as one value so a late reply
/// cannot be shown under another row's name.
struct SampleOutcome: Identifiable {
    let id = UUID()
    let response: CompanionSampleResponse
}

struct DashboardView: View {
    let snapshot: CompanionSnapshot
    @Bindable var model: CompanionModel

    /// What the Tame confirmation says.  It names no strength:  the
    /// Mac rereads its saved setting when the command arrives, and
    /// the setting can change between this snapshot and that moment,
    /// so a named strength would promise behavior the phone cannot
    /// guarantee (Jet, seq 651).  The shared builder states only
    /// what is always true — the action uses the Mac's current Tame
    /// setting, and the Mac cannot raise the priority back.
    private var tameConfirmationText: String {
        CompanionSnapshot.macTameConfirmation(
            appName: pendingTameRow?.name ?? "this app", hostName: snapshot.hostName
        )
    }
    /// The screenshot lane's flags keep their old names (HH-212) and land
    /// on the tab that now owns the surface: the Mac's three viewing panes
    /// on the Mac tab, Maintenance and the Disk Cleaner on Upkeep, and
    /// every Server flag on the Server tab.
    @State private var selectedTab: CompanionTab = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains(where: { $0.hasPrefix("-HogHunterServer") }) { return .server }
        if arguments.contains("-HogHunterMaintain") || arguments.contains("-HogHunterStorageCleaner") { return .upkeep }
        if arguments.contains("-HogHunterActivity") || arguments.contains("-HogHunterStorage") || arguments.contains("-HogHunterNetwork") { return .mac }
        // The Mac opens on Overview; the phone matches (HH-212).
        return .overview
    }()
    @State private var macPane: CompanionMacPane = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-HogHunterStorage") { return .storage }
        if arguments.contains("-HogHunterNetwork") { return .network }
        return .activity
    }()
    @AppStorage("hoghunter.ios.serverSection") private var storedServerSection = CompanionServerSection.activity.rawValue
    @AppStorage("hoghunter.ios.macOverviewRanking") private var macOverviewRanking = CompanionSort.cpu
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var serverReadingListID = UUID()
    @State private var sortOrder: CompanionSort = .cpu
    @State private var sortAscending: Bool = false
    /// Counts the sort requests this view has sent, so a reply for an older
    /// one cannot put a sort the Mac has already left back on the list.
    @State private var sortRequestGeneration: Int = 0
    @State private var networkSortOrder: CompanionNetworkSort = .connections
    @State private var appStorageSortOrder: CompanionAppStorageSort = .total
    /// The Mac's All/Running filter, mirrored here.
    @State private var appStorageShowsRunningOnly = false
    /// The Storage pane on screen.  Drives stays the default so the Mac's own
    /// disk usage keeps its place as the first storage a person sees.  The
    /// flags exist for the screenshot lane, which has to reach each pane.
    @State private var storageSubTab: CompanionStorageSubTab = {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-HogHunterStorageApps") { return .apps }
        return .drives
    }()
    @State private var showCleanConfirm = false
    @State private var pendingQuitRow: CompanionRow?
    @State private var isForceQuit = false
    @State private var showQuitConfirm = false
    @State private var lastQuitResult: CompanionQuitResponse?
    @State private var showQuitResultAlert = false
    @State private var pendingTameRow: CompanionRow?
    @State private var pendingTameAction = "tame"
    /// Action and result land as ONE value.  Holding them in separate `@State`
    /// let two in-flight tasks interleave, so a stale response could label a tame
    /// failure "Could Not Restore Priority" (or the reverse).
    @State private var lastTameOutcome: (action: String, result: CompanionTameResponse)?
    @State private var showTameConfirm = false
    @State private var showTameResultAlert = false
    @State private var showAddPathAlert = false
    @State private var newPathInput = ""
    // The screenshot lane launches the app with these flags to put each new
    // surface on screen (scripts/capture-app-screenshots.sh); nothing else sets them.
    @State private var showMacSettings = ProcessInfo.processInfo.arguments.contains("-HogHunterMacSettings")
    @State private var showVacuum = ProcessInfo.processInfo.arguments.contains("-HogHunterVacuum")
    @State private var showCleaner = ProcessInfo.processInfo.arguments.contains("-HogHunterCleaner")
        || ProcessInfo.processInfo.arguments.contains("-HogHunterCleanerExtreme")
    @State private var sampleOutcome: SampleOutcome? = ProcessInfo.processInfo.arguments.contains("-HogHunterSampleResult")
        ? SampleOutcome(response: CompanionModel.sampleSampleResponse(name: "Google Chrome", rowId: 1042))
        : nil
    /// A sample that finished while the Mac Settings sheet was open; shown when it closes.
    @State private var queuedSampleOutcome: SampleOutcome?
    @State private var pendingSampleRow: CompanionRow?
    @State private var showSampleConfirm = false

    /// Takes a widget tap's destination tab, if one is waiting.  The
    /// names are `CompanionDeepLink.openableTabs`, matched against the
    /// tab titles lowercased so the two lists cannot drift apart.
    private func consumeTabRequest() {
        guard let requested = model.takeTabRequest(),
              let tab = CompanionTab.allCases.first(where: { $0.rawValue.lowercased() == requested }) else { return }
        selectedTab = tab
    }

    private func consumeCleanRequest() {
        guard model.takeCleanRequest() else { return }
        // The link never calls triggerRemoteClean.  Offer the destructive
        // confirmation only when the Mac has opted in and this link is one
        // the Mac takes controls on.
        if CleanLinkPolicy.mayOfferCleanConfirmation(remoteCleanAllowed: snapshot.remoteCleanAllowed) && model.controlsReachable {
            showCleanConfirm = true
        } else {
            model.controlError = model.controlOffNote(optedIn: snapshot.remoteCleanAllowed == true, optInNote: CleanLinkPolicy.cleanOffNote)
        }
    }

    private func confirmQuit(row: CompanionRow, force: Bool) {
        pendingQuitRow = row
        isForceQuit = force
        showQuitConfirm = true
    }

    private func macIssuesAreCurrent(at date: Date) -> Bool {
        model.isDemoMode || CompanionFreshness.state(
            sampledAt: snapshot.sampledAt,
            lastSuccessfulRefresh: model.lastSuccessfulRefresh,
            now: date,
            sampleInterval: snapshot.settings?.backgroundRefreshInterval,
            throttledUntil: model.snapshotRetryAvailableAt
        ) == .live
    }

    /// Whether a Flagged Issue may show its button: the opt-in its action needs
    /// is on, and this link is one the Mac takes controls on.  The Mac also
    /// leaves the action off while the opt-in is off; this is the phone's half.
    private func issueActionAllowed(_ action: CompanionIssueAction) -> Bool {
        guard model.controlsReachable else { return false }
        switch action {
        case .quit: return snapshot.remoteQuitAllowed == true
        case .clean: return snapshot.remoteCleanAllowed == true
        case .retry:
            if case .available = snapshot.serverAccess { return true }
            return false
        }
    }

    /// Each button goes where the phone already goes for that action.  Quit
    /// takes the row the issue names to the usual confirmation, by row id,
    /// and the Mac's quit route checks it again.
    private func performIssueAction(_ issue: CompanionFlaggedIssue, _ action: CompanionIssueAction) {
        guard issueActionAllowed(action) else { return }
        switch action {
        case .quit:
            guard let row = snapshot.advertisedRows.first(where: { CompanionFlaggedIssue.quitIssueID(forRow: $0.id) == issue.id }), row.canQuit else {
                model.controlError = "That process is no longer in the list.\u{00A0} Wait for the list to refresh, then try again."
                return
            }
            confirmQuit(row: row, force: false)
        case .clean:
            showCleaner = true
        case .retry:
            // The Server tab shows the note under its Refresh button.  Anywhere
            // else the outcome goes to the alert, so a refusal is not silent.
            let onServerTab = selectedTab == .server
            Task {
                await model.refreshServer()
                if !onServerTab, let note = model.serverRefreshNote {
                    model.controlError = note
                }
            }
        }
    }

    private func confirmTame(row: CompanionRow, action: String) {
        pendingTameRow = row
        pendingTameAction = action
        showTameConfirm = true
    }

    /// Exclusion and view changes exist only when the Mac owner turned them on
    /// and this link is one the Mac takes controls on.  Anything else answers
    /// 403, so the phone does not offer buttons that cannot work.
    private var canEdit: Bool { snapshot.remoteEditAllowed == true && model.controlsReachable }

    /// The CPU rows' scale as the Mac reports it ("Per Core" or "Share of Machine").
    private var isMachineScale: Bool {
        let scale = snapshot.cpuScale.lowercased()
        return scale.contains("machine") || scale.contains("share")
    }

    /// Cores the Per Machine scale divides by.  An older Mac sends only the
    /// caption ("of all 10 cores").
    private var coreCount: Int {
        if let cores = snapshot.pulse.coreCount, cores > 0 { return cores }
        let digits = snapshot.pulse.cpuCaption.split(whereSeparator: { !$0.isNumber }).first.flatMap { Int($0) }
        return max(1, digits ?? 1)
    }

    /// Written in the spirit of the Mac's `CpuScale.explanation`, which
    /// this target does not compile: each row divides by its own machine's
    /// cores, so Mac rows use this Mac's count and server rows the server's.
    /// The server's count is left out while it is unknown, and then server
    /// rows stay per core, which Per Machine says when a server is set up.
    private var scaleExplanation: String {
        var serverCores: Int? = nil
        if let cores = snapshot.server?.cpu?.cores, cores > 0 {
            serverCores = cores
        }
        var hasServer = false
        if let server = snapshot.server, server.resolvedState() != .notConfigured {
            hasServer = true
        }
        let macText = coreCount == 1 ? "1 core" : "\(coreCount) cores"
        var counts = "this Mac: \(macText)"
        if let serverCores {
            counts += serverCores == 1 ? ", server: 1 core" : ", server: \(serverCores) cores"
        }
        if isMachineScale {
            let unknownServer = hasServer && serverCores == nil
                ? "\u{00A0} Server rows stay per core until the server reports its core count." : ""
            return "Per Machine divides each row by its own machine’s cores, so 100% means that whole machine (\(counts))." + unknownServer
        }
        return "Per Core matches Activity Monitor: 100% is one core fully busy, so one row can read more than 100% (\(counts))."
    }

    private static let editOffNote = "Changing exclusions and the Mac's view from iPhone is off.\u{00A0} Turn on Allow iPhone to Change Exclusions & View in Hog Hunter Settings > iPhone on your Mac."

    private var sortedRows: [CompanionRow] {
        // The authoritative shortlist for the chosen metric (HH-255), so a
        // local sort with Edit off still ranks the true leaders; an older
        // Mac sent no shortlist and the active rows are ranked as before.
        let base = snapshot.shortlistRows(memoryFirst: sortOrder == .memory)
        let sorted = base.sorted(by: { a, b in
            switch sortOrder {
            case .cpu:
                let aCpu = a.sortCPU
                let bCpu = b.sortCPU
                if abs(aCpu - bCpu) < 0.05 {
                    if a.sortMemory != b.sortMemory {
                        return a.sortMemory > b.sortMemory
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return aCpu > bCpu
            case .memory:
                let aMemStr = a.memoryText
                let bMemStr = b.memoryText
                if aMemStr == bMemStr {
                    if abs(a.sortCPU - b.sortCPU) >= 0.05 {
                        return a.sortCPU > b.sortCPU
                    }
                    if a.sortMemory != b.sortMemory {
                        return a.sortMemory > b.sortMemory
                    }
                    return a.name.localizedStandardCompare(b.name) == .orderedAscending
                }
                return a.sortMemory > b.sortMemory
            }
        })
        return sortAscending ? sorted.reversed() : sorted
    }

    /// Sends the phone's sort to the Mac, so the two lists agree about which
    /// app is on top.  The Mac's opt-in governs: without it the phone still
    /// sorts its own list and the Mac keeps the sort it has.
    ///
    /// The list is changed before the Mac answers, so a refused or failed
    /// change has to be undone.  Each request takes a number, and only the
    /// newest one may undo the change: an older answer must not put a sort
    /// the Mac has already left back on the list.
    private func sendSort(_ order: CompanionSort, ascending: Bool) {
        guard canEdit else { return }
        sortRequestGeneration += 1
        let generation = sortRequestGeneration
        Task {
            await model.switchSort(order.macValue, ascending: ascending)
            guard generation == sortRequestGeneration else { return }
            fallBackToMacSort()
        }
    }

    /// Falls back to the sort the Mac took.  `switchSort` refreshes before it
    /// returns, so the model's snapshot is the Mac's answer: a refused or
    /// failed change reverts instead of leaving the list sorted a way the
    /// Mac did not take.  Read through the model (a reference, always
    /// current), not this view's snapshot (a value, fixed when tapped).
    ///
    /// Only the newest request gets here, so a slow answer cannot undo a
    /// sort the person has made since.
    private func fallBackToMacSort() {
        guard let settings = model.snapshot?.settings else { return }
        if let macSort = CompanionSort(macValue: settings.sort), macSort != sortOrder {
            sortOrder = macSort
        }
        if settings.sortAscending != sortAscending {
            sortAscending = settings.sortAscending
        }
    }

    /// Takes the sort the Mac holds, so the phone shows what the Mac shows.
    /// A sort changed on the Mac reaches the phone here.
    private func syncSortFromMac() {
        guard let settings = snapshot.settings else { return }
        if let macSort = CompanionSort(macValue: settings.sort), macSort != sortOrder {
            sortOrder = macSort
        }
        if settings.sortAscending != sortAscending {
            sortAscending = settings.sortAscending
        }
    }

    private var sortedNetworkRows: [CompanionNetworkRow] {
        guard let rows = snapshot.network else { return [] }
        switch networkSortOrder {
        case .connections:
            return rows.sorted { a, b in
                if a.establishedCount != b.establishedCount {
                    return a.establishedCount > b.establishedCount
                }
                return a.uniqueRemoteHosts > b.uniqueRemoteHosts
            }
        case .hosts:
            return rows.sorted { a, b in
                if a.uniqueRemoteHosts != b.uniqueRemoteHosts {
                    return a.uniqueRemoteHosts > b.uniqueRemoteHosts
                }
                return a.establishedCount > b.establishedCount
            }
        }
    }

    private var sortedAppStorageRows: [CompanionAppStorageRow] {
        guard let apps = snapshot.storage?.topApps else { return [] }
        let filtered = appStorageShowsRunningOnly ? apps.filter { $0.isRunning == true } : apps
        switch appStorageSortOrder {
        case .total:
            return filtered.sorted { $0.totalBytes > $1.totalBytes }
        case .hidden:
            return filtered.sorted { $0.hiddenBytes > $1.hiddenBytes }
        case .bundle:
            return filtered.sorted { $0.bundleBytes > $1.bundleBytes }
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            if model.isDemoMode {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Sample data.\u{00A0} This is not your Mac.")
                        .font(.caption.weight(.semibold))
                    Spacer()
                    Button("Exit Preview") {
                        model.exitDemoMode()
                    }
                    .font(.caption.weight(.medium))
                    .buttonStyle(.bordered)
                    .frame(minHeight: 44)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.blue.opacity(0.12))
            }
            if model.snapshotVersionMismatch {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    Text("This Mac and this iPhone are on different versions.\u{00A0} Update Hog Hunter on both to see everything.")
                        .font(.caption.weight(.medium))
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
            }

            TabView(selection: $selectedTab) {
                ScrollViewReader { proxy in
                    List {
                        hostHeaderSection

                        // Overview is where "is anything wrong?" gets asked
                        // first, so the verdict for both machines leads it.
                        FlaggedIssuesSection(snapshot: snapshot, scope: .all,
                                              macReadingIsCurrent: macIssuesAreCurrent,
                                              canAct: issueActionAllowed, onAction: performIssueAction)

                        overviewHostShortcuts
                        overviewContent
                    }
                    .listStyle(.insetGrouped)
                    .refreshable { await model.refresh() }
                        .task {
                            guard ProcessInfo.processInfo.arguments.contains("-HogHunterSample"),
                                  ProcessInfo.processInfo.arguments.contains("-HogHunterOverviewStorage") else { return }
                            proxy.scrollTo("overviewMacStorage", anchor: .top)
                        }
                }
                .tabItem { Label(CompanionTab.overview.rawValue, systemImage: CompanionTab.overview.symbol) }
                .tag(CompanionTab.overview)

                List {
                    hostHeaderSection

                    macPanePickerSection

                    // The Mac's verdict sits beside the rows it names, on
                    // the pane where quit and tame live.
                    if macPane == .activity {
                        FlaggedIssuesSection(snapshot: snapshot, scope: .mac,
                                          macReadingIsCurrent: macIssuesAreCurrent,
                                          canAct: issueActionAllowed, onAction: performIssueAction)
                    }

                    switch macPane {
                    case .activity:
                        activityContent
                    case .storage:
                        storageContent
                    case .network:
                        networkContent
                    }
                }
                .listStyle(.insetGrouped)
                .refreshable { await model.refresh() }
                .tabItem { Label(CompanionTab.mac.rawValue, systemImage: CompanionTab.mac.symbol) }
                .tag(CompanionTab.mac)

                serverTab
                    .tabItem { Label(CompanionTab.server.rawValue, systemImage: CompanionTab.server.symbol) }
                    .tag(CompanionTab.server)

                List {
                    hostHeaderSection

                    maintainContent

                    upkeepCleanerContent
                }
                .listStyle(.insetGrouped)
                .refreshable { await model.refresh() }
                .tabItem { Label(CompanionTab.upkeep.rawValue, systemImage: CompanionTab.upkeep.symbol) }
                .tag(CompanionTab.upkeep)
            }
            .sheet(item: $model.serverActionOutcome) { outcome in
                ServerActionResultView(outcome: outcome)
            }
        }
        .confirmationDialog(
            "Clean \(snapshot.hostName)?",
            isPresented: $showCleanConfirm,
            titleVisibility: .visible
        ) {
            Button("Run Safe Clean", role: .destructive) {
                // The only place a Clean deep link can reach the Mac, and
                // only after the Mac opt-in on a link it takes controls on.
                // hoghunter://clean stops here.
                guard CleanLinkPolicy.mayOfferCleanConfirmation(remoteCleanAllowed: snapshot.remoteCleanAllowed) && model.controlsReachable else {
                    model.controlError = model.controlOffNote(optedIn: snapshot.remoteCleanAllowed == true, optInNote: CleanLinkPolicy.cleanOffNote)
                    return
                }
                Task { await model.triggerRemoteClean() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will safely trigger a Standard Clean on \(snapshot.hostName).\u{00A0} An APFS local snapshot will be taken first, and deleted items are moved to Trash.")
        }
        .confirmationDialog(
            "\(isForceQuit ? "Force Quit" : "Quit") \(pendingQuitRow?.name ?? "App")?",
            isPresented: $showQuitConfirm,
            titleVisibility: .visible
        ) {
            Button(isForceQuit ? "Force Quit" : "Quit", role: .destructive) {
                if let row = pendingQuitRow, row.pid != nil {
                    Task {
                        let res = await model.quitProcess(row: row, force: isForceQuit)
                        lastQuitResult = res
                        showQuitResultAlert = true
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(isForceQuit
                ? "Force quitting \(pendingQuitRow?.name ?? "this app") will terminate it immediately on \(snapshot.hostName).\u{00A0} Any unsaved work will be lost."
                : "Quitting \(pendingQuitRow?.name ?? "this app") will ask it to close gracefully on \(snapshot.hostName).")
        }
        .confirmationDialog(
            "\(pendingTameAction == "untame" ? "Restore Priority for" : "Tame") \(pendingTameRow?.name ?? "App")?",
            isPresented: $showTameConfirm,
            titleVisibility: .visible
        ) {
            Button(pendingTameAction == "untame" ? "Restore Priority" : "Tame App (Lower Priority)") {
                if let row = pendingTameRow, row.pid != nil {
                    let action = pendingTameAction
                    Task {
                        let res = await model.tameProcess(row: row, action: action)
                        lastTameOutcome = (action, res)
                        showTameResultAlert = true
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(pendingTameAction == "untame"
                ? "Asks \(snapshot.hostName) to put \(pendingTameRow?.name ?? "this app") back to normal CPU priority.\u{00A0} macOS only lets a privileged process raise a priority back, so Hog Hunter may not be able to restore it — if it cannot, the app stays slowed until it quits, and the result will say what happened."
                : tameConfirmationText)
        }
        .alert(
            lastTameOutcome?.result.error != nil
                ? (lastTameOutcome?.action == "untame" ? "Could Not Restore Priority" : "Could Not Tame App")
                : "Priority Updated",
            isPresented: $showTameResultAlert
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = lastTameOutcome?.result.error {
                Text(error)
            } else if let message = lastTameOutcome?.result.message {
                Text(message)
            } else {
                Text("Command delivered to \(snapshot.hostName).")
            }
        }
        .alert(
            lastQuitResult?.error != nil ? "Could Not Quit" : "Quit Request Delivered",
            isPresented: $showQuitResultAlert
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            if let error = lastQuitResult?.error {
                Text(error)
            } else if let message = lastQuitResult?.message {
                Text(message)
            } else {
                Text("Command delivered to \(snapshot.hostName).")
            }
        }
        .alert("Exclude Folder", isPresented: $showAddPathAlert) {
            TextField("Folder path (e.g. ~/Code/Project)", text: $newPathInput)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
            Button("Exclude") {
                let p = newPathInput
                Task { await model.addExcludedPath(p) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Enter a folder path on \(snapshot.hostName) to exclude from all disk cleaning.")
        }
        .alert(
            "The Mac Did Not Accept That",
            isPresented: Binding(
                get: { model.controlError != nil },
                set: { if !$0 { model.controlError = nil } }
            )
        ) {
            Button("OK", role: .cancel) { model.controlError = nil }
        } message: {
            Text(model.controlError ?? "")
        }
        .onAppear {
            consumeCleanRequest()
            consumeTabRequest()
            syncSortFromMac()
        }
        .onChange(of: model.showCleanDialogRequested) { _, _ in
            consumeCleanRequest()
        }
        .onChange(of: model.pendingTab) { _, _ in
            consumeTabRequest()
        }
        .onChange(of: snapshot.settings?.sort) { _, _ in
            syncSortFromMac()
        }
        .onChange(of: snapshot.settings?.sortAscending) { _, _ in
            syncSortFromMac()
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showMacSettings = true
                } label: {
                    Image(systemName: "slider.horizontal.3")
                }
                .accessibilityLabel("Mac Settings")
            }
        }
        .sheet(isPresented: $showMacSettings) {
            MacSettingsView(snapshot: snapshot, model: model)
        }
        .navigationDestination(isPresented: $showVacuum) {
            MaintainView(snapshot: snapshot, model: model)
        }
        .navigationDestination(isPresented: $showCleaner) {
            CleanerView(model: model)
        }
        .onChange(of: showMacSettings) { _, isOpen in
            if !isOpen, let queued = queuedSampleOutcome {
                queuedSampleOutcome = nil
                sampleOutcome = queued
            }
        }
        .confirmationDialog(
            "Sample \(pendingSampleRow?.name ?? "App")?",
            isPresented: $showSampleConfirm,
            titleVisibility: .visible
        ) {
            Button("Sample for 3 Seconds") {
                if let row = pendingSampleRow { runSample(row) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("\(snapshot.hostName) will watch \(pendingSampleRow?.name ?? "this app") for 3 seconds and save a report in Logs/HogHunter on the Mac.\u{00A0} Nothing is changed or closed.")
        }
        .sheet(item: $sampleOutcome) { outcome in
            SampleResultView(response: outcome.response, hostName: snapshot.hostName)
                .presentationDetents([.medium, .large])
        }
    }

    private func confirmSample(_ row: CompanionRow) {
        pendingSampleRow = row
        showSampleConfirm = true
    }

    private func runSample(_ row: CompanionRow) {
        Task {
            let response = await model.sampleProcess(row: row)
            // One sheet at a time: hold the result until Mac Settings closes.
            if showMacSettings {
                queuedSampleOutcome = SampleOutcome(response: response)
            } else {
                sampleOutcome = SampleOutcome(response: response)
            }
        }
    }

    private var selectedServerSection: CompanionServerSection {
        CompanionServerSection.screenshotSection ?? CompanionServerSection.stored(storedServerSection)
    }

    private var serverSectionSelection: Binding<CompanionServerSection> {
        Binding(get: { selectedServerSection }, set: selectServerSection)
    }

    private func selectServerSection(_ section: CompanionServerSection) {
        guard CompanionServerSection.screenshotSection == nil,
              CompanionServerSection.interactiveCases.contains(section) else { return }
        storedServerSection = section.rawValue
    }

    private var serverTab: some View {
        List {
            if case .available(let server) = snapshot.serverAccess, server.hasReading,
               ServerScreenshotFrame.current == .top || ServerScreenshotFrame.current == .section {
                CompanionPanePicker(
                    title: "Server Section",
                    options: CompanionServerSection.visibleSections(for: CompanionServerSection.screenshotSection),
                    selection: serverSectionSelection
                )
                .disabled(CompanionServerSection.screenshotSection != nil)
            }

            if !model.isDemoMode {
                Section {
                    NavigationLink {
                        CloudResourceList(store: .shared).navigationTitle("Cloud Resources")
                    } label: {
                        Label("Cloud Resources", systemImage: "server.rack")
                    }
                }
            }

            ServerTabContent(snapshot: snapshot, model: model, section: selectedServerSection)

            if selectedServerSection == .activity || selectedServerSection == .overview {
                FlaggedIssuesSection(snapshot: snapshot, scope: .server,
                                      macReadingIsCurrent: macIssuesAreCurrent,
                                      canAct: issueActionAllowed, onAction: performIssueAction)
            }
            if !model.isDemoMode {
                Section("Connection via Mac") {
                    macLinkFreshness
                }
            }
        }
        .listStyle(.insetGrouped)
        .refreshable {
            if issueActionAllowed(.retry) {
                await model.refreshServer()
            } else {
                await model.refresh()
            }
        }
        .id(serverReadingListID)
    }

    private var macPanePickerSection: some View {
        CompanionPanePicker(title: "Mac Pane", options: CompanionMacPane.allCases, selection: $macPane)
    }

    private var hostHeaderSection: some View {
        Section {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text(snapshot.hostName)
                        .font(.headline)
                    Text("\(snapshot.window) · \(snapshot.grouping) · \(snapshot.cpuScale)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    if !model.isDemoMode { macLinkFreshness }
                }
                Spacer()
                if model.saved?.remoteHost != nil {
                    Label("Remote", systemImage: "network")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            Capsule().fill(Color.accentColor.opacity(0.12))
                        )
                }
            }
            .accessibilityElement(children: .combine)
        }
    }

    private var macLinkFreshness: some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            let date = context.date
            Text(CompanionFreshness.freshnessText(
                sampledAt: snapshot.sampledAt,
                lastSuccessfulRefresh: model.lastSuccessfulRefresh,
                now: date,
                sampleInterval: snapshot.settings?.backgroundRefreshInterval,
                throttledUntil: model.snapshotRetryAvailableAt
            ))
            .font(.caption)
            .foregroundStyle(macIssuesAreCurrent(at: date) ? Color.secondary : Color.orange)
            if let wait = CompanionFreshness.countdownText(remainingSeconds: model.snapshotRetryRemaining(now: date)) {
                Text(wait)
                    .font(.caption)
                    .foregroundStyle(Color.orange)
            }
        }
    }

    /// The CPU and memory meters with their pills.  Overview and Activity
    /// both lead with these, the pair the Mac's own Overview opens with.
    @ViewBuilder
    private var metersAndPills: some View {
        HStack(alignment: .top, spacing: 12) {
            MeterCard(
                title: "CPU",
                value: snapshot.pulse.cpuPercent,
                headline: snapshot.pulse.cpuText,
                caption: snapshot.pulse.cpuCaption,
                severity: snapshot.pulse.cpuSeverity,
                history: snapshot.cpuHistory
            )
            MeterCard(
                title: "Memory",
                value: snapshot.pulse.memoryPercent,
                headline: snapshot.pulse.memoryText,
                caption: snapshot.pulse.memoryCaption,
                severity: snapshot.pulse.pressureSeverity
            )
        }
        .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
        if snapshot.pulse.swapText != nil || snapshot.pulse.pressureText != nil || snapshot.pulse.batteryText != nil || (snapshot.pulse.thermalState != nil && snapshot.pulse.thermalState != "nominal") {
            HStack(spacing: 8) {
                if let swap = snapshot.pulse.swapText {
                    Pill(text: swap, severity: snapshot.pulse.pressureSeverity)
                }
                if let pressure = snapshot.pulse.pressureText {
                    Pill(text: pressure, severity: snapshot.pulse.pressureSeverity)
                }
                if let battery = snapshot.pulse.batteryText {
                    Pill(text: (snapshot.pulse.isCharging == true ? "⚡ " : "🔋 ") + battery, severity: "calm")
                }
                if let thermal = snapshot.pulse.thermalState, thermal != "nominal" {
                    Pill(text: "Thermal: \(thermal)", severity: (thermal == "critical" || thermal == "serious") ? "hot" : "elevated")
                }
            }
        }
    }

    private var overviewActivitySection: some View {
        // The same shortlist the visible list ranks, so the overview can
        // never name a process the list cannot show; the overview's own
        // ranking only reorders that shared set (Kody, HH#437).
        let base = snapshot.shortlistRows(memoryFirst: sortOrder == .memory)
        let rows = macOverviewRanking == .memory ? base.rankedByMemory() : base.rankedByActivity()
        return Section("Mac Top Activity") {
            if rows.isEmpty {
                Text(snapshot.hasBaseline ? "Nothing is busy right now." : "Measuring…")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                macOverviewRankingPicker
                ForEach(Array(rows.prefix(6).enumerated()), id: \.element.id) { index, row in
                    HStack(spacing: 8) {
                        Text("#\(index + 1)")
                            .font(.caption.weight(.bold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(row.name)
                                .font(.subheadline.weight(.medium))
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 12) { macOverviewMetrics(row) }
                                    .fixedSize(horizontal: true, vertical: false)
                                VStack(alignment: .leading, spacing: 2) { macOverviewMetrics(row) }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(index + 1), \(row.name), CPU \(row.cpuText), Memory \(row.memoryText)")
                        macProcessMenu(row)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var macOverviewRankingPicker: some View {
        let picker = Picker("Rank Mac Activity By", selection: $macOverviewRanking) {
            Text("CPU").tag(CompanionSort.cpu)
            Text("Memory").tag(CompanionSort.memory)
        }
        if dynamicTypeSize.isAccessibilitySize {
            picker.pickerStyle(.menu)
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Text("Rank By")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                picker.pickerStyle(.segmented)
            }
        }
    }

    @ViewBuilder
    private func macOverviewMetrics(_ row: CompanionRow) -> some View {
        Text("CPU \(row.cpuText)")
            .font(.caption.weight(macOverviewRanking == .cpu ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(macOverviewRanking == .cpu ? .primary : .secondary)
        Text("Memory \(row.memoryText)")
            .font(.caption.weight(macOverviewRanking == .memory ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(macOverviewRanking == .memory ? .primary : .secondary)
    }

    private var overviewHostShortcuts: some View {
        Section {
            Button {
                macPane = .activity
                selectedTab = .mac
            } label: {
                Label("Mac Activity", systemImage: "laptopcomputer")
                    .labelStyle(.titleAndIcon)
            }
            if case .available(let server) = snapshot.serverAccess, server.hasReading {
                serverShortcut("Server Activity", systemImage: "waveform.path.ecg", section: .activity)
                serverShortcut("Server Storage", systemImage: "internaldrive", section: .storage)
                serverShortcut("Server Maintenance", systemImage: "wrench.and.screwdriver", section: .maintenance)
            } else {
                Button("Server", systemImage: "server.rack") {
                    selectedTab = .server
                }
            }
        }
    }

    private func serverShortcut(
        _ title: LocalizedStringKey, systemImage: String, section: CompanionServerSection
    ) -> some View {
        Button(title, systemImage: systemImage) {
            selectServerSection(section)
            // A shortcut can land from a scrolled Server list.  Picker taps
            // must not replace the list while its control is handling a tap.
            serverReadingListID = UUID()
            selectedTab = .server
        }
    }

    /// Resource summaries and Upkeep lead into both hosts’ activity previews.
    @ViewBuilder
    private var overviewContent: some View {
        Section("Mac") {
            metersAndPills
            if let storage = snapshot.storage {
                let drives = storage.drives ?? []
                if let boot = drives.first(where: { $0.isLocal }) {
                    macOverviewDriveRow(boot)
                        .id("overviewMacStorage")
                } else if storage.totalBytes > 0 {
                    // Older companions can have the boot summary without drive rows.
                    macOverviewDriveRow(CompanionDriveRow(
                        id: "/", name: "Macintosh HD", path: "/", totalBytes: storage.totalBytes,
                        availableBytes: storage.freeBytes, usedPercent: storage.usedPercent,
                        severity: storage.usedPercent > 90 ? "critical" : storage.usedPercent > 75 ? "warning" : "normal"
                    ))
                }
                ForEach(drives.filter { !$0.isLocal }) { drive in
                    macOverviewDriveRow(drive)
                }
            }
            Button("Mac Storage", systemImage: "internaldrive") {
                storageSubTab = .drives
                macPane = .storage
                selectedTab = .mac
            }
        }

        let server = snapshot.server.flatMap { reading in
            let state = reading.resolvedState()
            return state == .ok || state == .stale ? reading : nil
        }
        if let server, ServerOverviewSummary.hasNumbers(server) || server.resolvedState() == .stale {
            ServerOverviewSummary(server: server)
        } else {
            Section("Server") {
                Text(overviewServerStatus)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }

        Section {
            Button { selectedTab = .upkeep } label: {
                HStack(spacing: 8) {
                    MaintainSummaryRow(snapshot: snapshot)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the Upkeep tab")
        } header: {
            Text("Upkeep")
        }

        overviewActivitySection
        if let server {
            ServerOverviewActivity(server: server, controls: ServerRowControls(snapshot: snapshot, model: model))
        }
    }

    private func macOverviewDriveRow(_ drive: CompanionDriveRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(drive.name, systemImage: drive.isLocal ? "internaldrive" : "externaldrive")
                    .font(.subheadline)
                Spacer(minLength: 8)
                Text(drive.usedPercent.map { String(format: "%.0f%% used", $0) } ?? "Unavailable")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let percent = drive.usedPercent {
                ProgressView(value: min(max(percent / 100, 0), 1))
                    .tint(driveSeverityColor(drive.severity))
            }
            if let free = drive.availableBytes {
                Text("\(iPhoneStorage.format(bytes: free)) available")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var overviewServerStatus: String {
        switch snapshot.serverAccess {
        case .macTooOld: return ServerTabContent.tooOldNote
        case .optInOff: return ServerTabContent.optInNote
        case .notOnThisLink: return ServerTabContent.linkNote
        case .available(let server): return serverStripLine(server)
        }
    }

    /// One line about the server for the Overview strip.  The state comes
    /// first, so a stale or failed reading is never presented as current
    /// numbers; the numbers themselves are the Mac's own headline words.
    private func serverStripLine(_ server: CompanionServerStatus) -> String {
        switch server.resolvedState() {
        case .notConfigured:
            return "No server set up on the Mac."
        case .noReading:
            return "Waiting for the first reading."
        case .error:
            return server.errorText ?? "The last read failed."
        case .stale:
            return "This reading is stale.\u{00A0} The Server tab has what the Mac last saw."
        case .ok:
            let parts = [server.headline?.cpuText, server.headline?.memoryText, server.headline?.diskText].compactMap { $0 }
            return parts.isEmpty ? "Readings are on the Server tab." : parts.joined(separator: " · ")
        }
    }

    /// Maintenance on the Upkeep tab, above the Disk Cleaner sections.
    /// Its destination is unchanged.
    @ViewBuilder
    private var maintainContent: some View {
        Section("Maintain") {
            NavigationLink {
                MaintainView(snapshot: snapshot, model: model)
            } label: {
                MaintainSummaryRow(snapshot: snapshot)
            }
        }
    }

    @ViewBuilder
    private var activityContent: some View {
        // Explicit view boundaries keep the first render from resolving one
        // deeply nested generic type for meters, pickers, rows, and menus.
        Section { AnyView(metersAndPills) }

        Section {
            MacActivityOptions(
                window: Binding(
                    get: {
                        let window = snapshot.window.lowercased()
                        if window.contains("24") || window.contains("day") { return "24h" }
                        if window.contains("1") || window.contains("hour") { return "1h" }
                        return "now"
                    },
                    set: { next in
                        let window = next == "24h" ? "Past 24 Hours" : (next == "1h" ? "Past Hour" : "Now")
                        Task { await model.switchWindow(window) }
                    }
                ),
                grouping: Binding(
                    get: { snapshot.grouping.lowercased() == "processes" ? "processes" : "apps" },
                    set: { next in
                        let grouping = next == "processes" ? "Processes" : "Apps"
                        Task { await model.switchGrouping(grouping) }
                    }
                ),
                cpuScale: Binding(
                    get: { isMachineScale ? "machine" : "core" },
                    set: { next in
                        let scale = next == "machine" ? "Share of Machine" : "Per Core"
                        Task { await model.switchCpuScale(scale) }
                    }
                ),
                scaleExplanation: scaleExplanation
            )
            .disabled(!canEdit)

            if !canEdit {
                Text(model.controlOffNote(optedIn: snapshot.remoteEditAllowed == true, optInNote: Self.editOffNote))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        let rows = sortedRows
        Section {
            if rows.isEmpty {
                Text(snapshot.hasBaseline ? "Nothing is busy right now." : "Measuring…")
                    .foregroundStyle(.secondary)
            } else {
                let controlOffNote = model.controlOffNote(
                    optedIn: snapshot.remoteQuitAllowed == true,
                    optInNote: "Quit and Tame are off for \(snapshot.hostName).\u{00A0} Turn them on in Hog Hunter Settings > iPhone."
                )
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    MacActivityRankRow(
                        rank: index + 1,
                        memoryFirst: sortOrder == .memory,
                        sampling: model.samplingRowId == row.id,
                        menu: macProcessMenu(row),
                        controlOffNote: controlOffNote
                    )
                }
            }
        } header: {
            MacActivitySortHeader(
                title: snapshot.grouping == "Processes" ? "Busy Processes" : "Busy Apps",
                sort: Binding(
                    get: { sortOrder },
                    set: { next in
                        sortOrder = next
                        sortAscending = false
                        sendSort(next, ascending: false)
                    }
                ),
                ascending: sortAscending,
                toggleDirection: {
                    let next = !sortAscending
                    sortAscending = next
                    sendSort(sortOrder, ascending: next)
                }
            )
        }

        Section {
            Text(activityControlDescription(for: rows))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func activityControlDescription(for rows: [CompanionRow]) -> String {
        guard macProcessControlsOn else {
            return model.controlOffNote(
                optedIn: snapshot.remoteQuitAllowed == true,
                optInNote: "Quitting from iPhone is off.\u{00A0} Turn on Allow iPhone to Quit or Tame Apps & Processes in Hog Hunter Settings > iPhone on your Mac."
            )
        }
        if rows.contains(where: { $0.pid != nil }) {
            return "Open Actions beside a row to manage it on \(snapshot.hostName).\u{00A0} You confirm each action."
        }
        if rows.isEmpty {
            return "Remote control is enabled on \(snapshot.hostName).\u{00A0} Waiting for active process telemetry."
        }
        return "Process actions appear when live process identities are available."
    }

    private var macProcessControlsOn: Bool {
        snapshot.remoteQuitAllowed == true && model.controlsReachable
    }

    private func macProcessMenu(_ row: CompanionRow) -> MacProcessMenu {
        MacProcessMenu(
            row: row,
            controlsOn: macProcessControlsOn,
            samplingInProgress: model.samplingRowId != nil,
            confirmQuit: { confirmQuit(row: row, force: $0) },
            confirmTame: { confirmTame(row: row, action: $0) },
            confirmSample: { confirmSample(row) }
        )
    }

    @ViewBuilder
    private var storageContent: some View {
        Section {
            Picker("Storage Pane", selection: $storageSubTab) {
                ForEach(CompanionStorageSubTab.allCases) { pane in
                    Text(pane.rawValue).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        }

        // The viewing panes keep their old order: drives and folders under
        // Drives, per-app storage and the kind-of-data totals under Apps.
        // The cleaner and its exclusions moved to the Upkeep tab.
        if storageSubTab == .drives {
        // Mac storage is intentionally FIRST.  Prior to 1.0.6 the iPhone-storage
        // section sat on top and several users assumed it WAS the Mac storage
        // (the phone is showing its own storage, not the Mac's).  Putting the
        // Mac disk usage and the per-app breakdown up top is the principle that
        // answers "why does the iPhone show CPU and memory for the Mac but no
        // disk?" without burying the answer under a section titled differently.
        Section("Mac Disk Usage") {
            if let storage = snapshot.storage {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label("Macintosh HD", systemImage: "internaldrive")
                            .font(.headline)
                        Spacer()
                        Text(String(format: "%.0f%% Used", storage.usedPercent))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                    }

                    ProgressView(value: min(max(storage.usedPercent / 100.0, 0), 1.0))
                        .tint(storage.usedPercent > 90 ? Color.red : (storage.usedPercent > 75 ? Color.orange : Color.accentColor))

                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(iPhoneStorage.format(bytes: storage.usedBytes)) of \(iPhoneStorage.format(bytes: storage.totalBytes)) used")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                        Text(storage.freeText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    // What a Standard clean found on its last scan, when the
                    // Mac holds a current one.
                    if let cleanable = storage.standardCleanableText {
                        Label("Standard Clean: \(cleanable)", systemImage: "sparkles")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Text("Disk telemetry will update with next sample.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }

        // The drives the Mac has mounted, with where each one is mounted.
        // The old Mac layout showed the mount path and the new dashboard does
        // not, so the phone shows it here.
        if let drives = snapshot.storage?.drives, !drives.isEmpty {
            Section {
                ForEach(drives) { drive in
                    macDriveRow(drive)
                }
            } header: {
                Text("Mounted Drives")
            } footer: {
                Text("Every drive mounted on \(snapshot.hostName), with the path it is mounted at.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        // The Mac's largest folders, with the status line its own rows show.
        if let directories = snapshot.storage?.topDirectories, !directories.isEmpty {
            Section {
                ForEach(directories) { directory in
                    macDirectoryRow(directory)
                }
            } header: {
                Text("Top Directories")
            } footer: {
                Text("The largest folders on \(snapshot.hostName).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        }

        if storageSubTab == .apps {
        if let apps = snapshot.storage?.topApps, !apps.isEmpty {
            Section {
                ForEach(sortedAppStorageRows) { app in
                    macAppStorageRow(app)
                }
                if sortedAppStorageRows.isEmpty {
                    Text(appStorageShowsRunningOnly
                         ? "No running app is in the list from \(snapshot.hostName)."
                         : "No apps are in the list from \(snapshot.hostName).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if let scanned = snapshot.storage?.topAppsScannedAt {
                    HStack {
                        Spacer()
                        Text("Scanned \(Self.relativeTimeFormatter.localizedString(for: scanned, relativeTo: Date())) on \(snapshot.hostName).")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
            } header: {
                HStack {
                    Text("Mac Storage by App")
                    if apps.contains(where: { $0.isHiddenHeavy }) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.caption2)
                    }
                    Spacer()
                    Picker("Apps", selection: $appStorageShowsRunningOnly) {
                        Text("All").tag(false)
                        Text("Running").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .frame(width: 132)
                    .font(.caption)
                    Picker("Sort", selection: $appStorageSortOrder) {
                        ForEach(CompanionAppStorageSort.allCases) { sort in
                            Text(sort.rawValue).tag(sort)
                        }
                    }
                    .pickerStyle(.menu)
                    .font(.caption)
                }
            } footer: {
                Text("Showing \(sortedAppStorageRows.count) of the \(apps.count) apps the Mac sent, up to 40, sorted by \(appStorageSortOrder.rawValue.lowercased()).\u{00A0} Bundle is the .app; Hidden is everything else (Library/Caches, Containers, Group Containers, Saved State, etc.).\u{00A0} Running shows only apps the Mac saw open.\u{00A0} Open the Storage pane on the Mac for the full list and cleanup.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        // What the scanned apps add up to by kind of data, the Mac's subtitle.
        if let totals = snapshot.storage?.categoryTotals, !totals.isEmpty {
            Section {
                ForEach(totals) { total in
                    LabeledContent(total.title, value: total.text)
                }
            } header: {
                Text("Space by Kind")
            } footer: {
                Text("What the Mac's listed apps add up to on \(snapshot.hostName), by kind of data.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }

        if snapshot.storage?.topApps?.isEmpty ?? true, snapshot.storage != nil {
            // Storage summary landed but the per-app walk has not yet returned;
            // show a single "Scanning" hint instead of nothing so the section
            // does not silently disappear on first render.
            Section("Mac Storage by App") {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Scanning installed apps on \(snapshot.hostName).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }

        }

        if storageSubTab == .drives {
        Section("iPhone Storage") {
            if let phoneStorage = iPhoneStorage.summary() {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Label(phoneStorage.name, systemImage: "iphone")
                            .font(.headline)
                        Spacer()
                        Text(String(format: "%.0f%% Used", phoneStorage.usedPercent))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                    }

                    ProgressView(value: min(max(phoneStorage.usedPercent / 100.0, 0), 1.0))
                        .tint(phoneStorage.usedPercent > 90 ? Color.red : (phoneStorage.usedPercent > 80 ? Color.orange : Color.accentColor))

                    HStack {
                        Text(phoneStorage.usedText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(phoneStorage.freeText)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            } else {
                Text("Reading iPhone storage.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }

        }

    }

    /// The Disk Cleaner half of the Upkeep tab: the safe clean, the
    /// review-and-choose cleaner, and the exclusions both cleans honour.
    /// It sat inside Storage while Storage mixed viewing with deleting.
    @ViewBuilder
    private var upkeepCleanerContent: some View {
        Section("Disk & System Clutter") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Safe Mac Clean", systemImage: "sparkles")
                        .font(.headline)
                    Spacer()
                    if model.isCleaning || snapshot.cleanProgress?.isCleaning == true {
                        ProgressView()
                            .controlSize(.small)
                    }
                }
                Text("Runs a Standard clean on \(snapshot.hostName).\u{00A0} It clears caches, logs, and developer clutter, and can empty the Trash.\u{00A0} A safety copy is saved first.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if let progress = snapshot.cleanProgress, progress.isCleaning || model.isCleaning {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text(progress.statusText.isEmpty ? "Cleaning in progress…" : progress.statusText)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                            Spacer()
                            Text("\(Int(progress.progress * 100))%")
                                .font(.caption.monospacedDigit().weight(.bold))
                                .foregroundStyle(Color.accentColor)
                        }

                        ProgressView(value: max(0.05, progress.progress), total: 1.0)
                            .tint(.accentColor)

                        if let item = progress.currentItem, !item.isEmpty, item != progress.statusText {
                            Text(item)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }

                        if progress.totalItems > 0 {
                            HStack {
                                Text("\(progress.itemsCleaned) of \(progress.totalItems) items cleaned")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if progress.bytesReclaimed > 0 {
                                    Text("Estimated moved/removed: \(progress.formattedBytesReclaimed)")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.green)
                                }
                            }
                        }
                    }
                    .padding(10)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 8))
                }

                if let progress = snapshot.cleanProgress, progress.phase == "completed" {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Estimated moved/removed: \(progress.formattedBytesReclaimed) (\(progress.itemsCleaned) items)")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.green)
                            Text(CleanerSpaceObservation.text(progress.observedFreeBytesChange))
                                .font(.caption2).foregroundStyle(.secondary)
                            if let snap = progress.snapshotName {
                                Text("APFS Snapshot: \(snap)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                } else if let result = model.lastCleanResult {
                    HStack(spacing: 6) {
                        Image(systemName: "checkmark.circle.fill")
                            .foregroundStyle(.green)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Estimated moved/removed: \(result.formattedBytesReclaimed) (\(result.itemsRemoved) items)")
                                .font(.caption.weight(.medium)).foregroundStyle(.green)
                            Text(CleanerSpaceObservation.text(result.observedFreeBytesChange))
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if let error = model.cleanError ?? snapshot.cleanProgress?.error {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                Button {
                    showCleanConfirm = true
                } label: {
                    HStack {
                        Spacer()
                        if let progress = snapshot.cleanProgress, progress.isCleaning {
                            Text("Cleaning Mac… (\(Int(progress.progress * 100))%)")
                                .font(.subheadline.weight(.semibold))
                        } else if model.isCleaning {
                            Text("Cleaning Mac…")
                                .font(.subheadline.weight(.semibold))
                        } else {
                            Text("Clean Mac Clutter (Safe)")
                                .font(.subheadline.weight(.semibold))
                        }
                        Spacer()
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .disabled(model.isCleaning || snapshot.cleanProgress?.isCleaning == true || snapshot.remoteCleanAllowed != true || !model.controlsReachable)

                if snapshot.remoteCleanAllowed != true || !model.controlsReachable {
                    Text(model.controlOffNote(optedIn: snapshot.remoteCleanAllowed == true, optInNote: CleanLinkPolicy.cleanOffNote))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            NavigationLink {
                CleanerView(model: model)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Review & Choose What To Clean", systemImage: "list.bullet.rectangle")
                        .font(.subheadline.weight(.semibold))
                    Text("Scan, tick items, try Extreme Clean, and read the cleanup history.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }

        if let storage = snapshot.storage {
            Section("Cleanable Categories") {
                if let breakdown = storage.categoryBreakdown, !breakdown.isEmpty {
                    ForEach(breakdown) { category in
                        HStack(spacing: 12) {
                            Image(systemName: category.icon)
                                .font(.title3)
                                .frame(width: 24)
                                .foregroundStyle(category.isExcluded ? Color.secondary : Color.accentColor)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(category.title)
                                        .font(.body.weight(.medium))
                                        .foregroundStyle(category.isExcluded ? .secondary : .primary)
                                    if category.isExtremeOnly {
                                        StatusChip(text: "Extreme Only", tone: .caution)
                                    }
                                }
                                Text(category.description)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            Toggle("", isOn: Binding(
                                get: { !category.isExcluded },
                                set: { _ in
                                    Task { await model.toggleCategoryExclusion(id: category.id) }
                                }
                            ))
                            .labelsHidden()
                            .disabled(!canEdit)
                        }
                        .padding(.vertical, 2)
                    }
                } else {
                    let excludedCats = storage.excludedCategories ?? []
                    if !excludedCats.isEmpty {
                        Text("Excluded: \(excludedCats.joined(separator: ", "))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("All standard categories included.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("Custom Excluded Folders") {
                let paths = storage.excludedPaths ?? []
                if paths.isEmpty {
                    Text("No custom folders excluded.\u{00A0} Tap below to protect specific folders from cleaning.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(paths, id: \.self) { path in
                        HStack(spacing: 10) {
                            Image(systemName: "folder.badge.minus")
                                .foregroundStyle(.secondary)
                            Text(path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button(role: .destructive) {
                                Task { await model.removeExcludedPath(path) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                            .buttonStyle(.borderless)
                            .disabled(!canEdit)
                        }
                    }
                    .onDelete { indices in
                        for index in indices {
                            let path = paths[index]
                            Task { await model.removeExcludedPath(path) }
                        }
                    }
                    .deleteDisabled(!canEdit)
                }

                Button {
                    newPathInput = ""
                    showAddPathAlert = true
                } label: {
                    Label("Exclude Folder…", systemImage: "plus.circle")
                        .font(.subheadline.weight(.semibold))
                }
                .disabled(!canEdit)

                if !canEdit {
                    Text(model.controlOffNote(optedIn: snapshot.remoteEditAllowed == true, optInNote: Self.editOffNote))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Text("Excluded categories and folders are safely preserved across both Standard and Extreme clean runs on \(snapshot.hostName).")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var networkContent: some View {
        if let bandwidth = snapshot.bandwidth {
            Section {
                HStack(alignment: .top, spacing: 12) {
                    BandwidthCard(title: "Now", down: bandwidth.downText, up: bandwidth.upText, footnote: bandwidth.nowFootnote)
                    BandwidthCard(title: "24-Hour Peak", down: bandwidth.peakDownText, up: bandwidth.peakUpText, footnote: bandwidth.peakFootnote)
                }
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                Text(bandwidth.peakHelp)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if let error = bandwidth.error {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            } header: {
                Text("Bandwidth on \(snapshot.hostName)")
            }
        }

        Section {
            if !sortedNetworkRows.isEmpty {
                ForEach(sortedNetworkRows) { row in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Image(systemName: "network")
                                .foregroundStyle(.secondary)
                                .accessibilityHidden(true)
                            Text(row.name)
                                .font(.body.weight(.medium))
                            Text("PID \(row.pid)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(row.establishedCount) active")
                                .font(.subheadline.weight(.semibold).monospacedDigit())
                                .foregroundStyle(Color.accentColor)
                        }

                        if !row.sampleRemoteHosts.isEmpty {
                            Text(row.sampleRemoteHosts.joined(separator: ", "))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 2)
                }
            } else {
                VStack(alignment: .center, spacing: 8) {
                    Image(systemName: "network.slash")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text(snapshot.networkNote ?? "No high-bandwidth connections detected on \(snapshot.hostName).")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
            }
        } header: {
            HStack {
                Text("Active Network Connections")
                Spacer()
                if let rows = snapshot.network, rows.count > 1 {
                    Picker("Sort", selection: $networkSortOrder) {
                        ForEach(CompanionNetworkSort.allCases) { sort in
                            Text(sort.rawValue).tag(sort)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 160)
                }
            }
        }
    }

    private func rowColor(_ severity: String) -> Color {
        severity == "calm" ? Color.primary : CompanionColor.color(severity)
    }

    /// One row of the new "Mac Storage by App" section.  Mirrors the Mac
    /// pane's `StorageRowView` at a glance level: app name + total bytes on
    /// the top line, bundle vs hidden split on the bottom, and a red outline
    /// when the app owns way more outside the .app than inside it.
    @ViewBuilder
    private func macAppStorageRow(_ app: CompanionAppStorageRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if app.isHiddenHeavy {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                        .font(.caption2)
                        .accessibilityLabel("Hidden bytes flag")
                }
                Text(app.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                Text(app.totalText)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            HStack(spacing: 6) {
                Text("Bundle")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text(app.bundleText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text("·")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Text("Hidden")
                    .font(.caption2)
                    .foregroundStyle(app.isHiddenHeavy ? Color.red : Color.secondary)
                Text(app.hiddenText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(app.isHiddenHeavy ? .red : .secondary)
                if app.anyApproximate {
                    Text("Approx.")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
                Spacer()
            }
        }
        .padding(.vertical, 4)
        .listRowBackground(
            RoundedRectangle(cornerRadius: 6)
                .fill(app.isHiddenHeavy ? Color.red.opacity(0.06) : Color.clear)
                .padding(.vertical, 1)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(app.name), total \(app.totalText), bundle \(app.bundleText), hidden \(app.hiddenText)\(app.isHiddenHeavy ? ", flagged: hidden exceeds five times bundle and over two hundred megabytes" : "")")
    }

    /// One mounted drive: its name, where it is mounted, and how full it is.
    /// The mount path is the point of the row, so it is shown under the name
    /// rather than hidden in a tooltip.
    @ViewBuilder
    private func macDriveRow(_ drive: CompanionDriveRow) -> some View {
        let capacity = drive.availableBytes.map { available in
            if let total = drive.totalBytes {
                return "\(iPhoneStorage.format(bytes: available)) available of \(iPhoneStorage.format(bytes: total))"
            }
            return "\(iPhoneStorage.format(bytes: available)) available"
        } ?? drive.totalBytes.map { "\(iPhoneStorage.format(bytes: $0)) total" }

        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Label(drive.name, systemImage: drive.isLocal ? "internaldrive" : "externaldrive")
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                Spacer()
                Text(drive.usedPercent.map { String(format: "%.0f%% used", $0) } ?? "unavailable")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            if let percent = drive.usedPercent {
                ProgressView(value: min(max(percent / 100.0, 0), 1.0))
                    .tint(driveSeverityColor(drive.severity))
            }

            if let capacity {
                Text(capacity)
                    .font(.subheadline)
                    .foregroundStyle(.primary)
            }

            Text(drive.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(drive.name), mounted at \(drive.path), \(drive.usedPercent.map { String(format: "%.0f percent used", $0) } ?? "usage unavailable")\(capacity.map { ", \($0)" } ?? "")")
    }

    /// The Mac's own colours for a drive: green while there is room, orange
    /// while it fills up, red when it is nearly full, and grey when the Mac
    /// could not read the capacity.
    private func driveSeverityColor(_ severity: String) -> Color {
        switch severity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "normal": return .green
        case "warning": return .orange
        case "critical": return .red
        default: return .secondary
        }
    }

    /// One of the Mac's largest directories: its name, where it is, how big it
    /// is, and the short status line the Mac shows under its own row.
    @ViewBuilder
    private func macDirectoryRow(_ directory: CompanionDirectoryRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(directory.name)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                // The Mac formatted this, so the phone shows it as it is.
                Text(directory.bytesText)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
            }

            Text(directory.path)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)

            if !directory.detail.isEmpty {
                Text(directory.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(directory.name), \(directory.bytesText), \(directory.path)\(directory.detail.isEmpty ? "" : ", \(directory.detail)")")
    }

    static let relativeTimeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()
}

private struct CompanionPanePicker<Pane: Hashable & RawRepresentable>: View where Pane.RawValue == String {
    let title: LocalizedStringKey
    let options: [Pane]
    @Binding var selection: Pane
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        Section {
            if dynamicTypeSize.isAccessibilitySize {
                picker.pickerStyle(.menu)
            } else {
                picker
                    .pickerStyle(.segmented)
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            }
        }
    }

    private var picker: some View {
        Picker(title, selection: $selection) {
            ForEach(options, id: \.self) { pane in
                Text(pane.rawValue).tag(pane)
            }
        }
    }
}

private struct MacActivityOptions: View {
    @Binding var window: String
    @Binding var grouping: String
    @Binding var cpuScale: String
    var scaleExplanation: String

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                label("Timing")
                Picker("Window", selection: $window) {
                    Text("Now").tag("now")
                    Text("1 Hour").tag("1h")
                    Text("24 Hours").tag("24h")
                }
                .pickerStyle(.segmented)
            }
            HStack(spacing: 8) {
                label("Grouping")
                Picker("Grouping", selection: $grouping) {
                    Text("Apps").tag("apps")
                    Text("Processes").tag("processes")
                }
                .pickerStyle(.segmented)
            }
            HStack(spacing: 8) {
                label("CPU Scale")
                Picker("CPU Scale", selection: $cpuScale) {
                    Text("Per Core").tag("core")
                    Text("Per Machine").tag("machine")
                }
                .pickerStyle(.segmented)
            }
            Text(scaleExplanation)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.vertical, 2)
    }

    private func label(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .frame(width: 68, alignment: .leading)
    }
}

private struct MacActivitySortHeader: View {
    var title: LocalizedStringKey
    @Binding var sort: CompanionSort
    var ascending: Bool
    var toggleDirection: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(title)
            Spacer()
            Picker("Rank Processes By", selection: $sort) {
                ForEach(CompanionSort.allCases) { sort in
                    Text(sort.rawValue).tag(sort)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 150)

            Button(action: toggleDirection) {
                Image(systemName: ascending ? "arrow.up" : "arrow.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .padding(5)
                    .background(Color(.secondarySystemBackground), in: Circle())
            }
            .accessibilityLabel(ascending ? "Sort lowest first" : "Sort highest first")
        }
    }
}

private struct MacActivityRankRow: View {
    var rank: Int
    var memoryFirst: Bool
    var sampling: Bool
    var menu: MacProcessMenu
    var controlOffNote: String

    var body: some View {
        HStack(spacing: 4) {
            MacActivityRankLabel(rank: rank, row: menu.row, memoryFirst: memoryFirst, sampling: sampling)
            menu
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if menu.controlsOn && menu.row.canQuit && menu.row.pid != nil {
                Button(role: .destructive) {
                    menu.confirmQuit(false)
                } label: {
                    Label("Quit", systemImage: "xmark.circle")
                }
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if menu.controlsOn, menu.row.canTame != false, menu.row.pid != nil {
                if menu.row.isTamed == true {
                    Button {
                        menu.confirmTame("untame")
                    } label: {
                        Label("Restore", systemImage: "hare")
                    }
                    .tint(.blue)
                } else {
                    Button {
                        menu.confirmTame("tame")
                    } label: {
                        Label("Tame", systemImage: "tortoise")
                    }
                    .tint(.orange)
                }
            }
        }
        .contextMenu {
            if menu.controlsOn {
                menu.actions
            } else {
                Text(controlOffNote)
            }
        }
    }
}

private struct MacActivityRankLabel: View {
    var rank: Int
    var row: CompanionRow
    var memoryFirst: Bool
    var sampling: Bool

    var body: some View {
        HStack(spacing: 10) {
            Text("#\(rank)")
                .font(.caption.weight(.bold).monospacedDigit())
                .foregroundStyle(rank <= 3 ? Color.orange : Color.secondary)
                .frame(width: 26, alignment: .leading)

            Image(systemName: row.isApp ? "app.fill" : "cpu")
                .frame(width: 20)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Text(row.name)
                        .font(.body.weight(.medium))
                        .lineLimit(2)
                    if sampling {
                        ProgressView()
                            .controlSize(.mini)
                            .accessibilityLabel("Sampling")
                    }
                    if row.isSleepBlocker == true {
                        Image(systemName: "moon.fill")
                            .font(.caption)
                            .foregroundStyle(.indigo)
                            .accessibilityLabel("Preventing Sleep")
                    }
                    if row.isTamed == true {
                        StatusChip(text: "Tamed", tone: .notice)
                            .accessibilityLabel("Tamed")
                    }
                }
                Text(row.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 2) {
                if memoryFirst {
                    Text(row.memoryText)
                        .font(.body.weight(.bold).monospacedDigit())
                        .foregroundStyle(Color.primary)
                    Text(row.cpuText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                } else {
                    Text(row.cpuText)
                        .font(.body.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                    Text(row.memoryText)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Color.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct MacProcessMenu: View {
    var row: CompanionRow
    var controlsOn: Bool
    var samplingInProgress: Bool
    var confirmQuit: (Bool) -> Void
    var confirmTame: (String) -> Void
    var confirmSample: () -> Void

    var body: some View {
        if controlsOn, row.pid != nil {
            Menu {
                actions
            } label: {
                Label("Actions for \(row.name)", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .font(.body.weight(.medium))
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    var actions: some View {
        if row.canTame != false, row.pid != nil {
            if row.isTamed == true {
                Button {
                    confirmTame("untame")
                } label: {
                    Label("Restore Normal Priority", systemImage: "hare")
                }
            } else {
                Button {
                    confirmTame("tame")
                } label: {
                    Label("Tame App (Lower Priority)", systemImage: "tortoise")
                }
            }
        }

        if row.pid != nil {
            Button {
                confirmSample()
            } label: {
                Label("Sample for 3 Seconds", systemImage: "waveform.path.ecg")
            }
            .disabled(samplingInProgress)
        }

        if row.canQuit, row.pid != nil {
            Button {
                confirmQuit(false)
            } label: {
                Label("Quit \(row.name)", systemImage: "xmark.circle")
            }
            Button(role: .destructive) {
                confirmQuit(true)
            } label: {
                Label("Force Quit \(row.name)", systemImage: "bolt.horizontal.circle")
            }
        } else if let reason = row.quitBlockReason {
            Text("Protected: \(reason)")
        }
    }
}

private struct MeterCard: View {
    let title: String
    let value: Double
    let headline: String
    let caption: String
    let severity: String
    /// Recent readings, oldest first.  Drawn with the same sparkline the Mac
    /// menu bar uses once there are enough to draw.
    var history: [Double]? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(headline)
                .font(.title3.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            ProgressView(value: min(max(value / 100, 0), 1))
                .tint(CompanionColor.color(severity))
            if let history, history.count >= 2 {
                CpuSparklineView(samples: history, width: 120, height: 24)
                    .accessibilityLabel("Recent CPU")
                    .accessibilityValue("Latest \(Int(history.last ?? 0)) percent")
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("\(headline), \(caption)")
    }
}

/// One of the Network tab's two bandwidth cards.  The Mac sends the text,
/// so this prints it as received.
private struct BandwidthCard: View {
    let title: String
    let down: String
    let up: String
    let footnote: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            rateRow(symbol: "arrow.down", word: "Download", text: down)
            rateRow(symbol: "arrow.up", word: "Upload", text: up)
            Text(footnote)
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue("Download \(down), Upload \(up).\u{00A0} \(footnote)")
    }

    private func rateRow(symbol: String, word: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption2.weight(.bold))
                .foregroundStyle(.secondary)
                .accessibilityLabel(word)
            Text(text)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }
}

/// What a Sample for 3 Seconds produced.  The report itself stays on the Mac.
struct SampleResultView: View {
    let response: CompanionSampleResponse
    let hostName: String
    @Environment(\.dismiss) private var dismiss

    private var succeeded: Bool { response.status == "ok" }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(
                        succeeded ? "Sample Saved" : "Could Not Sample",
                        systemImage: succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                    )
                    .font(.headline)
                    .foregroundStyle(succeeded ? Color.green : Color.orange)
                    if let text = response.error ?? response.message {
                        Text(text)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
                if succeeded {
                    Section("Report on \(hostName)") {
                        if let name = response.fileName {
                            LabeledContent("File") {
                                Text(name)
                                    .font(.caption.monospaced())
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                        if let bytes = response.bytes {
                            LabeledContent("Size", value: iPhoneStorage.format(bytes: UInt64(max(0, bytes))))
                        }
                    }
                    if let summary = response.summary, !summary.isEmpty {
                        Section {
                            ForEach(Array(summary.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                        } header: {
                            Text("Busiest Call Sites")
                        } footer: {
                            Text("The first lines of the report's top-of-stack summary.\u{00A0} Open the file on the Mac for the full call graph.")
                        }
                    }
                }
            }
            .navigationTitle(response.name.isEmpty ? "Sample" : response.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

private struct Pill: View {
    let text: String
    let severity: String

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .foregroundStyle(severity == "calm" ? Color.secondary : CompanionColor.color(severity))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.primary.opacity(0.06))
            )
    }
}

struct RemoteConnectSheet: View {
    @Bindable var model: CompanionModel

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Tailscale Name, IP, or Domain", text: $model.remoteHostDraft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)

                    LabeledContent("Port") {
                        TextField("\(model.remoteUseTLS ? 443 : CompanionModel.defaultPort)", text: $model.remotePortDraft)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospacedDigit())
                    }

                    Toggle("Use HTTPS / Cloudflare Tunnel", isOn: $model.remoteUseTLS)
                } header: {
                    Text("Mac Address")
                } footer: {
                    Text("Use your Mac's Tailscale name (like my-mac.tailnet.ts.net on port \(CompanionModel.defaultPort)), or a Cloudflare Tunnel hostname over HTTPS on port 443.\u{00A0} Over Tailscale this iPhone can do everything the Mac allows it.\u{00A0} Over a Cloudflare Tunnel it shows the Mac's figures only: type the pairing code, because quitting, taming, cleaning, the Robotic Vacuum and settings changes need your local network or Tailscale.")
                }

                Section {
                    SecureField("Leave Blank to Approve on Mac", text: $model.remoteCodeDraft)
                        .accessibilityLabel("Pairing Code")
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))

                    TextField("Mac Name (Optional)", text: $model.remoteNameDraft)
                } header: {
                    Text("Pairing Code")
                } footer: {
                    Text("Leave the code blank and your Mac will ask whether to allow this iPhone.\u{00A0} Or type the code from Hog Hunter Settings > iPhone.")
                }

                if model.isWaitingForRemoteApproval {
                    Section {
                        Label("Check your Mac and click Allow.", systemImage: "desktopcomputer")
                            .font(.subheadline.weight(.semibold))
                    }
                }

                if let error = model.remoteConnectError {
                    Section {
                        Text(error)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }

                Section {
                    TimelineView(.periodic(from: Date(), by: 1)) { context in
                        let retrySeconds = model.codeRetryRemaining(now: context.date)
                        Button {
                            model.startRemoteConnect()
                        } label: {
                            HStack {
                                Spacer()
                                if model.isConnectingRemote {
                                    ProgressView()
                                        .padding(.trailing, 6)
                                }
                                Text(model.isWaitingForRemoteApproval ? "Waiting for Mac…" : (model.isConnectingRemote ? "Connecting…" : "Connect to Mac"))
                                    .font(.body.weight(.semibold))
                                Spacer()
                            }
                        }
                        .disabled(model.isConnectingRemote || retrySeconds > 0 ||
                                  model.remoteHostDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        if let countdown = CompanionFreshness.countdownText(remainingSeconds: retrySeconds) {
                            Text(countdown)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("Connect by Address")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: model.cancelRemoteConnect)
                }
            }
            .onChange(of: model.remoteUseTLS) { _, isTLS in
                if isTLS && model.remotePortDraft == "\(CompanionModel.defaultPort)" {
                    model.remotePortDraft = "443"
                } else if !isTLS && model.remotePortDraft == "443" {
                    model.remotePortDraft = "\(CompanionModel.defaultPort)"
                }
            }
            .onChange(of: model.remoteHostDraft) { _, newHost in
                if newHost.lowercased().hasPrefix("https://") && !model.remoteUseTLS {
                    model.remoteUseTLS = true
                    if model.remotePortDraft == "\(CompanionModel.defaultPort)" {
                        model.remotePortDraft = "443"
                    }
                }
            }
        }
    }
}

enum CompanionColor {
    static func color(_ severity: String) -> Color {
        switch severity {
        case "hot":
            return Color(red: 0.75, green: 0.18, blue: 0.16)
        case "elevated":
            return Color(red: 0.80, green: 0.52, blue: 0.10)
        default:
            return Color.accentColor
        }
    }
}
