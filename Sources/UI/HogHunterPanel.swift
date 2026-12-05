import AppKit
import ApplicationServices
import SwiftUI

@MainActor
private enum DashboardMountedDrives {
    /// The same store the companion snapshot reads, so the panel and the
    /// phone always agree about what is mounted.
    static let shared = MountedDriveStore.shared
}

enum PanelTab: String, CaseIterable, Identifiable {
    case overview = "Overview"
    case activity = "Activity"
    case storage = "Storage"
    case maintenance = "Maintenance"
    case network = "Network"

    var id: String { rawValue }
    static var hostSections: [Self] { allCases.filter { $0 != .overview } }
}

struct HogHunterPanel: View {
    @EnvironmentObject private var store: HogStore
    /// SwiftUI's own "open the Settings scene" action.  Sending
    /// `showSettingsWindow:` to `NSApp` by hand is silently dropped here and
    /// the gear button did nothing; this is the supported path.
    @Environment(\.openSettings) private var openSettings
    @State private var selectedTab: PanelTab = .overview
    @AppStorage("dashboardHostScope") private var hostScopeRawValue = HostScope.mac.rawValue
    enum StorageSubTab: String, CaseIterable, Identifiable {
        case apps = "Installed Apps"
        case clean = "Disk Cleaner"
        case drives = "Drives & Folders"

        var id: String { rawValue }
    }

    /// The Storage sub-tab after something asks to open Drives.  Leaving
    /// the cleaner sub-tab mid-clean would destroy its store and cancel the
    /// clean (see the Storage picker), so only that case keeps its sub-tab
    /// and the page alone changes.  Any other sub-tab switches: a clean the
    /// iPhone started runs without the embedded cleaner, and Apps and Drives
    /// share one Storage view, so neither unmounts a running clean.
    nonisolated static func subTabOpeningDrives(from current: StorageSubTab, isCleaning: Bool) -> StorageSubTab {
        current == .clean && isCleaning ? .clean : .drives
    }

    @ObservedObject private var mountedDrives: MountedDriveStore
    @State private var driveReadAttempted = false
    @State private var mountedDrivePage = 0
    @State private var pendingQuit: HogRow?
    @State private var hasVisitedStorage = false
    @State private var hasVisitedNetwork = false
    @State private var storageSubTab: StorageSubTab = .apps
    @State private var overviewSummaryHeight: CGFloat?
    private var storageViewTabBinding: Binding<StorageTab> {
        Binding(
            get: {
                storageSubTab == .clean ? .diskCleaner : .appStorage
            },
            set: { newTab in
                if newTab == .diskCleaner {
                    storageSubTab = .clean
                } else if newTab == .appStorage {
                    storageSubTab = .apps
                }
            }
        )
    }
    @State private var beakX: CGFloat = HogHunterPanel.panelWidth - 55
    /// Measured height of the quick view's fixed content (header,
    /// flagged issues, uncapped summary, feedback, plus the
    /// activity list's 100pt minimum) as laid out by the hidden
    /// sizing stack.  Nil until the first measurement lands.
    @State private var quickViewFixedContentHeight: CGFloat?
    @State private var panelInstanceId = UUID()
    private var directoryUsage: DirectoryUsageStore { store.directoryUsage }
    let isQuickView: Bool

    init(isQuickView: Bool = false, initialTab: PanelTab = .overview,
         initialStorageSubTab: StorageSubTab = .apps,
         mountedDrives: MountedDriveStore? = nil) {
        self.isQuickView = isQuickView
        _mountedDrives = ObservedObject(wrappedValue: mountedDrives ?? DashboardMountedDrives.shared)
        _selectedTab = State(initialValue: initialTab)
        _storageSubTab = State(initialValue: initialStorageSubTab)
        _hasVisitedStorage = State(initialValue: initialTab == .storage)
        _hasVisitedNetwork = State(initialValue: initialTab == .network)
    }

    enum HostScope: String, CaseIterable, Identifiable {
        case mac = "This Mac"
        case server = "Server"
        var id: String { rawValue }
        var title: String { self == .mac ? "Mac" : rawValue }
    }

    /// Overview is shared; the server snapshot has no Network detail.
    /// The remaining pages each own a distinct part of the snapshot.
    static func serverSection(for tab: PanelTab) -> VPSResourceSection? {
        switch tab {
        case .overview: return nil
        case .activity: return .activity
        case .storage: return .storage
        case .maintenance: return .maintenance
        case .network: return nil
        }
    }

    private var hostScope: HostScope {
        get { HostScope(rawValue: hostScopeRawValue) ?? .mac }
        nonmutating set { hostScopeRawValue = newValue.rawValue }
    }

    private var dashboard: some View {
        HStack(spacing: 0) {
            sidebar

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text(pageTitle)
                        .font(.system(size: 20, weight: .semibold))
                    if selectedTab != .overview && hostScope == .mac && store.isStale {
                        lateReadingsControl
                    }
                    Spacer(minLength: 8)
                }
                Divider()
                ZStack(alignment: .topLeading) {
                    if selectedTab == .activity {
                        Group {
                            if hostScope == .mac {
                                activityContent
                            } else {
                                VPSResourceCardView(store: store.maintain.vpsStore, section: .activity,
                                                    control: store.serverControl, maintenance: store.serverMaintenance,
                                                    cpuScale: store.cpuScale)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if selectedTab == .overview {
                        overview
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else if selectedTab == .maintenance && hostScope == .mac {
                        MaintainView(store: store.maintain, showHeader: true)
                    } else if (selectedTab != .network || hostScope != .mac)
                                && (selectedTab != .storage || hostScope != .mac) {
                        ScrollView {
                            dashboardPage
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }
                    if hasVisitedStorage || selectedTab == .storage {
                        VStack(alignment: .leading, spacing: 12) {
                            capacityCards

                            Picker("Storage Section", selection: $storageSubTab) {
                                ForEach(StorageSubTab.allCases) { tab in
                                    Text(tab.rawValue).tag(tab)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            // A clean in flight lives in the Disk Cleaner view's
                            // store, so switching sub-tabs mid-clean would destroy
                            // it and cancel the clean while the companion snapshot
                            // still reports cleaning.  The picker waits instead.
                            .disabled(store.activeCleanProgress?.isCleaning == true)

                            ZStack {
                                StorageView(runningBundleIds: { store.runningBundleIdsSnapshot() },
                                            maintainStore: store.maintain, embeddedInPanel: true,
                                            isTabActive: selectedTab == .storage && hostScope == .mac && storageSubTab != .drives,
                                            externalTab: storageViewTabBinding,
                                            initialTab: .appStorage,
                                            includesMaintenance: false, autoScanCleaner: true,
                                            showModePicker: false)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                    .opacity(storageSubTab == .drives ? 0 : 1)
                                    .allowsHitTesting(storageSubTab != .drives)
                                    .accessibilityHidden(storageSubTab == .drives)

                                if storageSubTab == .drives {
                                    ScrollView {
                                        VStack(alignment: .leading, spacing: 14) {
                                            mountedDriveList
                                            Divider()
                                            CodingDirectoriesView(store: directoryUsage)
                                        }
                                        .padding(.vertical, 4)
                                    }
                                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        .opacity(selectedTab == .storage && hostScope == .mac ? 1 : 0)
                        .allowsHitTesting(selectedTab == .storage && hostScope == .mac)
                        .accessibilityHidden(selectedTab != .storage || hostScope != .mac)
                    }
                    if hasVisitedNetwork || selectedTab == .network {
                        // Kept mounted for the same reason as Storage: NetworkView
                        // owns a NetworkStore that scans with lsof, and rebuilding it
                        // on every tab switch would drop the snapshot, the sort order,
                        // and restart the scan.
                        NetworkView(bundleResolver: { pid in store.lookup(pid: pid) },
                                    bandwidth: store.bandwidth,
                                    cachedIconProvider: { store.cachedIcon(bundleIdentifier: $0) },
                                    embeddedInPanel: true,
                                    isTabActive: selectedTab == .network && hostScope == .mac)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            .opacity(selectedTab == .network && hostScope == .mac ? 1 : 0)
                            .allowsHitTesting(selectedTab == .network && hostScope == .mac)
                            .accessibilityHidden(selectedTab != .network || hostScope != .mac)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .padding(18)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .onReceive(DetachedWindowManager.shared.$destination) { destination in
            guard let destination else { return }
            hostScope = .mac
            switch destination {
            case .activity:
                selectedTab = .activity
            case .cleaner:
                storageSubTab = .clean
                selectedTab = .storage
            case .drives:
                storageSubTab = Self.subTabOpeningDrives(
                    from: storageSubTab, isCleaning: store.activeCleanProgress?.isCleaning == true)
                selectedTab = .storage
            }
        }
        .frame(minWidth: Self.dashboardMinimumWidth, minHeight: 580)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    /// Overview is global; the host picker governs only the pages below it.
    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 5) {
            sectionButton(.overview)
            Divider().padding(.vertical, 4)
            scopeTabs
                .padding(.horizontal, 6)
                .padding(.bottom, 5)
            // The server has no network reading, so its rail leaves Network
            // out instead of leading to a page that only says so.
            ForEach(PanelTab.hostSections.filter { hostScope == .mac || $0 != .network }) { tab in
                sectionButton(tab)
            }
            Spacer(minLength: 0)
            Button {
                openSettingsWindow()
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .help("Open Hog Hunter Settings")
            .accessibilityLabel("Settings")
        }
        .frame(width: 154)
        .padding(12)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    /// "Mac" and "Server" as a pair of tabs at the top of the rail.
    private var scopeTabs: some View {
        HStack(spacing: 4) {
            ForEach(HostScope.allCases) { scope in
                Button {
                    hostScope = scope
                    if selectedTab == .overview || (scope == .server && selectedTab == .network) {
                        selectedTab = .activity
                    }
                } label: {
                    Text(scope.title)
                        .font(.system(size: 11, weight: (selectedTab != .overview && hostScope == scope) ? .semibold : .regular))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                        .background((selectedTab != .overview && hostScope == scope) ? Color.accentColor.opacity(0.16) : .clear,
                                    in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits((selectedTab != .overview && hostScope == scope) ? [.isSelected] : [])
                .accessibilityLabel(scope.title)
            }
        }
    }

    private func sectionButton(_ tab: PanelTab) -> some View {
        Button {
            selectedTab = tab
        } label: {
            Label(tab.rawValue, systemImage: tabSymbol(tab))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(selectedTab == tab ? Color.accentColor.opacity(0.12) : .clear,
                            in: RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selectedTab == tab ? [.isSelected] : [])
    }

    /// Only host-specific pages name one host.
    private var pageTitle: String {
        selectedTab == .overview ? "Overview" : "\(hostScope.title) \(selectedTab.rawValue)"
    }

    private func tabSymbol(_ tab: PanelTab) -> String {
        switch tab {
        case .overview: return "house"
        case .activity: return "chart.bar.xaxis"
        case .storage: return "internaldrive"
        case .maintenance: return "wrench.and.screwdriver"
        case .network: return "network"
        }
    }

    @ViewBuilder
    private var dashboardPage: some View {
        if hostScope == .server {
            serverPage
        } else {
            switch selectedTab {
            case .overview: overview
            case .activity: activityContent
            case .storage: EmptyView()
            case .maintenance, .network: EmptyView()
            }
        }
    }

    private var serverPage: some View {
        VStack(alignment: .leading, spacing: 12) {
            switch selectedTab {
            case .network:
                Text("Remote per-process connections and network rates are unavailable.")
                    .foregroundStyle(.secondary)
            case .maintenance:
                remoteMaintenanceCard
            case .storage:
                Button("Open Server Disk Cleaner") { selectedTab = .maintenance }
            case .overview, .activity:
                EmptyView()
            }
            // The card directly, the way the Activity branch draws it:
            // ServerStatusView would add its own wrapper for nothing.
            if let section = Self.serverSection(for: selectedTab) {
                VPSResourceCardView(store: store.maintain.vpsStore, section: section,
                                    control: store.serverControl, maintenance: store.serverMaintenance,
                                    cpuScale: store.cpuScale)
            }
        }
    }

    /// The one action the server scope can take.
    ///
    /// The server scope used to be display-only: the owner could read the
    /// server's CPU, memory and disks but could not act on them.  The remote
    /// maintenance step is the step that belongs to the server, and it is the
    /// same step the Mac's Maintenance tab runs, against the same configured
    /// host.
    private var remoteMaintenanceCard: some View {
        RemoteMaintenanceCard(maintain: store.maintain, control: store.serverMaintenance,
                                serverControl: store.serverControl)
    }

    private var activityContent: some View {
        let issues = store.flaggedIssues
        return VStack(alignment: .leading, spacing: 9) {
            // The quick view's card caps at three.  Every flagged issue is
            // listed here, with the same per-issue actions, so View-all lands
            // on the whole set rather than on a tab that hides them.
            if !issues.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    HHSectionHeader("Flagged Issues")
                    ForEach(issues) { issue in
                        flaggedIssueRow(issue)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .hhCard(.regular)
            }
            // The same tiles the server page draws: CPU, Memory and Swap,
            // evened out to one height.  The core count is in the CPU
            // caption, where the server puts its own.
            HStack(alignment: .top, spacing: 10) {
                macCpuTile
                macMemoryTile
                if store.pulse.swapTotalBytes > 0 {
                    macSwapTile
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            pillRow(memoryPills + thermalPills)
            captions
            HHSectionHeader("Top Processes") { controls }
            list.frame(maxHeight: .infinity)
            footer
        }
    }

    private var overview: some View {
        GeometryReader { viewport in
            let sectionSpacing: CGFloat = 12
            let minimumActivityHeight: CGFloat = 160
            let summaryLimit = max(0, viewport.size.height - sectionSpacing - minimumActivityHeight)
            VStack(alignment: .leading, spacing: sectionSpacing) {
                ScrollView(.vertical) {
                    overviewSummary
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.height.rounded(.up) }) { height in
                            overviewSummaryHeight = height
                        }
                }
                // Only a short window needs the summary to scroll. The
                // Activity lists get the space beyond its measured content.
                .frame(height: min(overviewSummaryHeight ?? summaryLimit, summaryLimit))
                .scrollBounceBehavior(.basedOnSize)
                .accessibilityLabel("Resource Summary")

                CompactActivityLists(vps: store.maintain.vpsStore, isOverview: true)
                    .frame(minHeight: minimumActivityHeight, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .accessibilityLabel("Overview of Mac and server resources")
    }

    private var overviewSummary: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                overviewLinks(for: .mac)
                overviewLinks(for: .server)
            }
            if store.isStale { lateReadingsControl }
            cpuSection
            ramSection
            storageSection
            if store.maintain.vpsStore.configuredHost.isEmpty {
                Text("No server configured.\u{00A0} Set an SSH host in Settings to see server readings.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func overviewLinks(for scope: HostScope) -> some View {
        HStack(spacing: 6) {
            Label(scope.title, systemImage: scope == .mac ? "laptopcomputer" : "server.rack")
                .font(.subheadline.weight(.semibold))
            Spacer(minLength: 4)
            Button("Activity") {
                hostScope = scope
                selectedTab = .activity
            }
            .accessibilityLabel("\(scope.title) Activity")
            Button("Storage") {
                hostScope = scope
                if scope == .mac {
                    storageSubTab = Self.subTabOpeningDrives(
                        from: storageSubTab, isCleaning: store.activeCleanProgress?.isCleaning == true)
                }
                selectedTab = .storage
            }
            .accessibilityLabel("\(scope.title) Storage")
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .frame(maxWidth: .infinity)
        .hhCard(.regular)
        .accessibilityElement(children: .contain)
    }

    /// Shared by the menu bar and the dashboard.  Clicking it reads the Mac again.
    private var lateReadingsControl: some View {
        let age = max(0, Int(Date().timeIntervalSince(store.pulse.sampledAt)))
        return Button {
            _ = store.tick()
        } label: {
            // The one stale marker both hosts use; the spoken label below
            // still says what is late.
            HHStaleChip(help: "The last reading is \(age) seconds old.\u{00A0} Click to read again.", size: 11)
        }
        .buttonStyle(.plain)
        .help("The last reading is \(age) seconds old.\u{00A0} Click to read again.")
        .accessibilityLabel("Readings are late")
        .accessibilityHint("Reads the Mac again")
    }

    @ViewBuilder
    private var panelActionFeedback: some View {
        if store.lastNotice != nil || store.lastError != nil {
            VStack(alignment: .leading, spacing: 3) {
                if let notice = store.lastNotice {
                    // Two lines bound the layout budget; the tooltip keeps
                    // the full message reachable (Kody, HH#431).
                    Text(notice).foregroundStyle(.secondary).lineLimit(2).help(notice)
                }
                if let error = store.lastError {
                    Text(error).foregroundStyle(.red).lineLimit(2).help(error)
                }
            }
            .font(.system(size: 10.5))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Consolidated drop-down menu bar window.  Combines system alerts/flagged issues,
    /// graphical CPU meters, RAM usage, storage of all kinds (Mac internal/external and
    /// Server root / fleet-extra), and active hogs in a single high-density view.
    private var quickView: some View {
        // The summary is at its natural height (no scroll, the layout the
        // menu bar window wants) unless the fixed content — header,
        // flagged issues, summary, feedback, plus the activity list's
        // 100pt minimum — would overrun the fixed 640pt frame (a full
        // page of drives plus flagged-issue banners plus feedback), in
        // which case the summary scrolls in a bounded region instead.
        // The decision is measured, not guessed: a hidden sizing stack
        // lays out the same fixed sections with a 100pt activity
        // placeholder and reports its height, so the activity list's row
        // count — its ideal height grows with every running process —
        // can never select the cap (Kody, HH#431).  The uncapped layout
        // clips in the overfull case (Sentry, HH#431): the header is
        // pushed off the top of the window and the feedback off the bottom.
        let capped = (quickViewFixedContentHeight ?? 0) > Self.panelHeight
        return VStack(alignment: .leading, spacing: 9) {
            quickViewHeader
            flaggedIssuesSection
            summarySection(capped: capped)
            CompactActivityLists(vps: store.maintain.vpsStore, isOverview: false)
                .frame(minHeight: 100, maxHeight: .infinity, alignment: .topLeading)
            panelActionFeedback
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .padding(.top, 18)
        .frame(width: Self.panelWidth, height: Self.panelHeight)
        .background(
            DockedPanelShape(beakX: beakX, isDocked: true)
                .fill(Color(nsColor: .windowBackgroundColor))
        )
        .overlay(
            DockedPanelShape(beakX: beakX, isDocked: true)
                .stroke(Color(nsColor: .separatorColor).opacity(0.8), lineWidth: 1)
        )
        .background(MenuBarAnchorFinder { x in beakX = x })
        .background(quickViewSizingStack)
    }

    /// Hidden stack that measures the quick view's fixed content — header,
    /// flagged issues, uncapped summary, feedback — with a 100pt stand-in
    /// for the activity list's minimum height, at the same spacing and
    /// padding as the live stack.  Its height decides the summary cap;
    /// the activity list itself is deliberately absent so its row count
    /// cannot participate in the decision.
    private var quickViewSizingStack: some View {
        VStack(alignment: .leading, spacing: 9) {
            quickViewHeader
            flaggedIssuesSection
            summarySection(capped: false)
            Color.clear.frame(height: 100)
            panelActionFeedback
        }
        .font(.system(size: 11))
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .padding(.top, 18)
        .fixedSize(horizontal: false, vertical: true)
        .hidden()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { newHeight in
            if quickViewFixedContentHeight != newHeight { quickViewFixedContentHeight = newHeight }
        }
    }

    /// The quick-view header row: hog icon, title, and the Cleaner /
    /// Dashboard / settings controls.
    private var quickViewHeader: some View {
        HStack(spacing: 6) {
            Image("HogProfile")
                .renderingMode(.original)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 16, height: 14)
            Text("Hog Hunter")
                .font(.system(size: 13, weight: .semibold))
            if store.isStale {
                lateReadingsControl
            }
            Spacer()
            Button("Cleaner", systemImage: "sparkles") {
                HogActions.hidePanels()
                DetachedWindowManager.shared.openCleaner(store: store)
            }
            .help("Open Disk Cleaner")
            Button("Dashboard", systemImage: "rectangle.split.2x1") {
                HogActions.hidePanels()
                DetachedWindowManager.shared.openDetachedWindow(store: store)
            }
            .help("Open Dashboard")
            settingsMenu
        }
    }

    /// The resource summary: CPU, memory, and storage at natural height.
    /// Every section in it is bounded (storage pages its drives at five
    /// to a page), and at its natural height it overran the old 240pt
    /// scroll frame by a few points, which bought a purposeless
    /// few-pixel scroll at the top of the window — so it is fixed, not a
    /// scroll region, whenever it fits.  Only the measured fallback
    /// caps it: when the fixed content would overrun the 640pt frame, the
    /// summary scrolls internally instead of the panel clipping.
    @ViewBuilder
    private func summarySection(capped: Bool) -> some View {
        let summary = VStack(alignment: .leading, spacing: 9) {
            cpuSection
            ramSection
            storageSection
        }
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        if capped {
            ScrollView(.vertical) { summary }
                .frame(height: Self.quickViewSummaryFallbackHeight)
                .accessibilityIdentifier("quickViewSummaryFallbackScroll")
                .accessibilityLabel("Resource summary, scroll for more drives")
        } else {
            summary
                .accessibilityLabel("Resource summary")
        }
    }

    // MARK: - Flagged Issues Section

    private var flaggedIssuesSection: some View {
        let issues = store.flaggedIssues
        return Group {
            if issues.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield.fill")
                        .foregroundStyle(.green)
                        .font(.system(size: 11))
                    Text("All Systems Calm")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6)
                        .fill(Color.green.opacity(0.08))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.green.opacity(0.25), lineWidth: 1)
                )
            } else {
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Image(systemName: issues.first?.priority.systemImage ?? "exclamationmark.triangle.fill")
                            .foregroundStyle(issues.first?.priority.color ?? .orange)
                            .font(.system(size: 11))
                        Text("Flagged Issues")
                            .font(.system(size: 11, weight: .semibold))
                        Spacer()
                        Text("\(issues.count) \(issues.count == 1 ? "Alert" : "Alerts")")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }

                    // The top 3 issues by priority; View All lists the rest.
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(issues.prefix(3))) { issue in
                            flaggedIssueRow(issue)
                        }
                    }
                    if issues.count > 3 {
                        Button("View All \(issues.count) Alerts") {
                            HogActions.hidePanels()
                            DetachedWindowManager.shared.openActivity(store: store)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: 9.5))
                        .padding(.top, 2)
                    }
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8)
                        .fill(Color(nsColor: .controlBackgroundColor))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke((issues.first?.priority.color ?? Color.secondary).opacity(0.35), lineWidth: 1)
                )
            }
        }
    }

    private func flaggedIssueRow(_ issue: FlaggedIssue) -> some View {
        HStack(alignment: .top, spacing: 5) {
            // The shared chip, not yellow ink on a yellow wash, which fell
            // far below 4.5:1 in Light.  Fixed widths line the titles up
            // down the list whatever the badge and host say.
            ContrastChip(text: issue.priority.badgeText, tone: Self.chipTone(issue.priority), size: 8)
                .fixedSize()
                .frame(width: 58, alignment: .leading)

            HStack(spacing: 2) {
                Image(systemName: issue.host.systemImage)
                    .font(.system(size: 8))
                    .accessibilityHidden(true)
                Text(issue.host.rawValue)
                    .font(.system(size: 8.5, weight: .medium))
            }
            .foregroundStyle(.secondary)
            .frame(width: 44, alignment: .leading)

            VStack(alignment: .leading, spacing: 1) {
                Text(issue.title)
                    .font(.system(size: 9.5, weight: .semibold))
                    .lineLimit(isQuickView ? 1 : 2)
                Text(issue.message)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(isQuickView ? 2 : 3)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel("\(issue.title), \(issue.message)")
            .help("\(issue.title)\n\(issue.message)")

            Spacer(minLength: 4)

            if let action = issue.actionTitle {
                Button(action) {
                    handleIssueAction(issue)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .font(.system(size: 8.5))
                .accessibilityLabel(issueActionLabel(action, for: issue))
                .accessibilityHint(issue.message)
            }
        }
    }

    private func issueActionLabel(_ action: String, for issue: FlaggedIssue) -> String {
        if action == "Quit", let row = quitTarget(for: issue) {
            return "Quit \(row.name), \(row.detail)"
        }
        if issue.id.hasPrefix("mac.drive.") {
            return "\(action), \(issue.title), \(issue.message)"
        }
        return "\(action), \(issue.title), \(issue.host.rawValue)"
    }

    private func quitTarget(for issue: FlaggedIssue) -> HogRow? {
        store.rows.first { $0.canQuit && CompanionFlaggedIssue.quitIssueID(forRow: $0.id) == issue.id }
    }

    private static func chipTone(_ priority: FlaggedPriority) -> ContrastChip.Tone {
        switch priority {
        case .critical: return .critical
        case .high, .medium: return .caution
        case .low, .info: return .neutral
        }
    }

    private func handleIssueAction(_ issue: FlaggedIssue) {
        switch issue.actionTitle {
        case "Clean":
            // A boot-drive issue opens the Disk Cleaner.  An external drive
            // opens Drives & Folders instead: the cleaner refuses external
            // volumes, so it would be the wrong place to send anyone.
            if isQuickView { HogActions.hidePanels() }
            if issue.id.hasPrefix("mac.drive.") {
                DetachedWindowManager.shared.openDrives(store: store)
            } else {
                DetachedWindowManager.shared.openCleaner(store: store)
            }
        case "Retry":
            store.maintain.vpsStore.fetch(force: true)
        case "Quit":
            pendingQuit = quitTarget(for: issue)
        default:
            if isQuickView { HogActions.hidePanels() }
            DetachedWindowManager.shared.openActivity(store: store)
        }
    }

    // MARK: - CPU Section (Mac & Server side by side)

    /// The two machines, side by side, each with its own graph.
    ///
    /// They used to stack, and the Mac's graph was a sparkline pinned to 36
    /// points inside a full-width row, so it read as a small drawing in a
    /// large space.  Now each machine has half the width and a bar graph
    /// that fills it, and the two can be read against each other.
    private var cpuSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HHSectionHeader("CPU", systemImage: "cpu", density: .compact)

            // Each pair ends at one height whichever side has the longer
            // caption (HH-252): the columns fill the height the row gives.
            HStack(alignment: .top, spacing: 6) {
                macCPUColumn
                if !store.maintain.vpsStore.configuredHost.isEmpty {
                    serverCPUColumn
                }
            }
            .fixedSize(horizontal: false, vertical: true)

            if let topHog = store.currentTopHog {
                HStack(spacing: 4) {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 8))
                        .foregroundStyle(.secondary)
                    Text("Top: \(topHog.name) (\(HogFormat.cpu(topHog.cpuPercent, scale: store.cpuScale, coreCount: store.pulse.coreCount)))")
                        .font(.system(size: 8.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
        }
    }

    // Value digits read in the primary color, not the severity color: Jay
    // (2026-11-20) asked for black numbers because the yellow severity text
    // was too hard to read.  The severity color stays on the graphs and bars.

    private var macCPUColumn: some View {
        VStack(alignment: .leading, spacing: 3) {
            HHHostColumnHeader(systemImage: "laptopcomputer", title: "Mac",
                               value: store.hasBaseline ? String(format: "%.0f%%", store.pulse.cpuPercent) : "—")

            // The drop-down follows the CPU History Chart setting too; it
            // used to draw bars whatever the setting said (HH-252).
            CpuHistoryChartView(history: store.cpuMinuteHistory, height: isQuickView ? 26 : 30)

            // The header already says the percent, so the caption says what
            // the graph covers, as the server's says its load.
            Text(store.hasBaseline
                 ? "\(store.pulse.coreCount) cores · Last 30 min"
                 : "\(store.pulse.coreCount) cores · \(HHReadingText.measuring)")
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    /// The marker shown beside the server's readings while refresh is
    /// failing: the numbers on screen are the last good reading, not the
    /// server's state now.  The shared stale chip, so the Mac and the server
    /// say it the same way.
    private var serverStaleChip: some View {
        HHStaleChip(help: "Refresh is failing.\u{00A0} These are the last successful server readings.", size: 8)
    }

    /// The server's host name, for the help on every "Server" title: the
    /// visible title is the same word on every column, as in the rail.
    private var serverHostHelp: String {
        let vps = store.maintain.vpsStore
        return "Server: " + (vps.snapshot?.host ?? vps.configuredHost)
    }

    private var serverCPUColumn: some View {
        // The number and its stale marker come from one evaluation, so they
        // cannot disagree about which reading is on screen at the staleness
        // deadline: a fresh live reading over an old snapshot is not stale,
        // and a fresh snapshot under an aged-out live reading is not either.
        let shownCpu = store.maintain.vpsStore.displayCpuWithSource
        let cpu = shownCpu.cpu
        let isStale = !shownCpu.isLive && store.maintain.vpsStore.isStale
        return VStack(alignment: .leading, spacing: 3) {
            HHHostColumnHeader(systemImage: "server.rack", title: "Server",
                               value: cpu.map { String(format: "%.0f%%", $0.pct) } ?? "—",
                               help: serverHostHelp) {
                if isStale { serverStaleChip }
            }

            CpuHistoryChartView(history: store.maintain.vpsStore.cpuHistory, height: isQuickView ? 26 : 30)

            Text(cpu.map { "\($0.cores) cores · Load \(String(format: "%.2f", $0.load1))" }
                 ?? (store.maintain.vpsStore.isLoading ? HHReadingText.reading : HHReadingText.none))
                .font(.system(size: 8.5))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    // MARK: - Memory Section (Mac & Server)

    private var ramSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HHSectionHeader("Memory", systemImage: "memorychip", density: .compact)

            // Mac on the left half, server on the right half.
            HStack(alignment: .top, spacing: 6) {
                macRAMColumn
                if !store.maintain.vpsStore.configuredHost.isEmpty {
                    serverRAMColumn
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private static func chipTone(_ severity: Severity) -> ContrastChip.Tone {
        switch severity {
        case .calm: return .neutral
        case .elevated: return .caution
        case .hot: return .critical
        }
    }

    /// A thin severity bar for the compact columns.
    private func compactBar(fraction: Double, tint: Color, height: CGFloat = 4) -> some View {
        let clamped = fraction.isFinite ? min(max(fraction, 0), 1) : 0
        return GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color(nsColor: .separatorColor).opacity(0.3))
                RoundedRectangle(cornerRadius: 2)
                    .fill(tint)
                    .frame(width: geo.size.width * CGFloat(clamped))
            }
        }
        .frame(height: height)
    }

    /// "X of Y", then swap the same way, on both hosts whenever the host
    /// reports a swap total.
    private func compactMemoryCaption(_ memory: String, swapUsed: UInt64, swapTotal: UInt64) -> some View {
        let swap = swapTotal > 0 ? " · Swap \(HogFormat.memory(swapUsed)) of \(HogFormat.memory(swapTotal))" : ""
        return Text(memory + swap)
            .font(.system(size: 8.5).monospacedDigit())
            .foregroundStyle(.secondary)
            .lineLimit(1)
    }

    private var macRAMColumn: some View {
        let pulse = store.pulse
        let severity = Severity.forPressure(pulse.pressure)
        return VStack(alignment: .leading, spacing: 3) {
            HHHostColumnHeader(systemImage: "laptopcomputer", title: "Mac",
                               value: pulse.memoryUsedBytes > 0 ? String(format: "%.0f%%", pulse.memoryPercent) : "—") {
                // Title Case like the Activity page's pressure pill, on the
                // shared chip so it stays readable in Light.
                ContrastChip(text: pulse.pressure == .unknown ? "Unavailable" : pulse.pressure.displayLabel,
                             tone: Self.chipTone(severity), size: 8)
                    .fixedSize()
                    .help(pulse.pressure == .unknown
                          ? "No memory-pressure reading right now."
                          : "Memory pressure: how hard the Mac is working to find free memory.")
            }

            compactBar(fraction: pulse.memoryPercent / 100, tint: severity.color)

            compactMemoryCaption(pulse.memoryUsedBytes > 0
                                 ? "\(HogFormat.memory(pulse.memoryUsedBytes)) of \(HogFormat.memory(pulse.totalMemoryBytes))"
                                 : "\(HogFormat.memory(pulse.totalMemoryBytes)) total",
                                 swapUsed: pulse.swapUsedBytes, swapTotal: pulse.swapTotalBytes)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    private var serverRAMColumn: some View {
        let vps = store.maintain.vpsStore
        let reading = vps.snapshot?.memory.flatMap { $0.totalBytes > 0 && $0.usedBytes >= 0 ? $0 : nil }
        return VStack(alignment: .leading, spacing: 3) {
            HHHostColumnHeader(systemImage: "server.rack", title: "Server",
                               value: reading.map { String(format: "%.0f%%", $0.usedPercentage) } ?? "—",
                               help: serverHostHelp) {
                if vps.isStale { serverStaleChip }
            }

            if let mem = reading {
                compactBar(fraction: mem.usedPercentage / 100, tint: mem.severity.color)
                compactMemoryCaption("\(HogFormat.memory(UInt64(max(0, mem.usedBytes)))) of \(HogFormat.memory(UInt64(max(0, mem.totalBytes))))",
                                     swapUsed: UInt64(max(0, vps.snapshot?.swap?.usedBytes ?? 0)),
                                     swapTotal: UInt64(max(0, vps.snapshot?.swap?.totalBytes ?? 0)))
            } else {
                Text(vps.isLoading ? HHReadingText.reading : HHReadingText.none)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    // MARK: - Storage Section (Mac Internal/External & Server Root/Fleet-Extra)

    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            HHSectionHeader("Storage", systemImage: "internaldrive", density: .compact)

            // Mac on the left half, server on the right half.
            HStack(alignment: .top, spacing: 6) {
                macStorageColumn
                if !store.maintain.vpsStore.configuredHost.isEmpty {
                    serverStorageColumn
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// The rows name the drive only: the column's own header says which
    /// host it is, so "Mac (…)" and "Server (…)" no longer eat the width
    /// the numbers need.
    private var macStorageColumn: some View {
        VStack(alignment: .leading, spacing: 4) {
            HHHostColumnHeader(systemImage: "laptopcomputer", title: "Mac")

            // Mac Internal Boot Drive
            if let disk = store.diskSpace {
                quickStorageRow(
                    name: "Internal",
                    help: "The Mac's internal drive, mounted at /",
                    icon: "internaldrive",
                    freeBytes: disk.freeBytes,
                    totalBytes: disk.totalBytes,
                    usedFraction: disk.usedFraction
                )
            }

            // Every mounted Mac drive, whatever it is named
            ForEach(pagedMountedDrives) { drive in
                quickStorageRow(
                    name: drive.name,
                    help: "\(drive.name), mounted at \(drive.path)",
                    icon: "externaldrive",
                    freeBytes: drive.availableBytes.map { UInt64($0) },
                    totalBytes: drive.totalBytes.map { UInt64($0) },
                    usedFraction: drive.usedPercent.map { $0 / 100 }
                )
            }

            mountedDrivePageControls(compact: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    private var serverStorageColumn: some View {
        let vps = store.maintain.vpsStore
        return VStack(alignment: .leading, spacing: 4) {
            HHHostColumnHeader(systemImage: "server.rack", title: "Server", help: serverHostHelp) {
                if vps.isStale { serverStaleChip }
            }

            // Server Root /
            if let root = vps.snapshot?.rootDevice {
                quickStorageRow(
                    name: "Root /",
                    help: "The server's root disk, mounted at /",
                    icon: "internaldrive",
                    freeBytes: UInt64(exactly: root.freeBytes),
                    totalBytes: root.estimatedTotalBytes.flatMap { UInt64(exactly: $0) },
                    estimatedTotal: true,
                    usedFraction: root.freeBytes >= 0 ? root.usedFraction : nil,
                    host: .server
                )
            }

            // Server Fleet Extra /mnt/fleet-extra
            if let extra = vps.snapshot?.fleetExtraDevice {
                quickStorageRow(
                    name: "Fleet Extra",
                    help: "The server's fleet-extra volume, mounted at /mnt/fleet-extra",
                    icon: "externaldrive.connected.to.line.below",
                    freeBytes: UInt64(exactly: extra.freeBytes),
                    totalBytes: extra.estimatedTotalBytes.flatMap { UInt64(exactly: $0) },
                    estimatedTotal: true,
                    usedFraction: extra.freeBytes >= 0 ? extra.usedFraction : nil,
                    host: .server
                )
            }

            if vps.snapshot?.rootDevice == nil, vps.snapshot?.fleetExtraDevice == nil {
                Text(vps.isLoading ? HHReadingText.reading : HHReadingText.none)
                    .font(.system(size: 8.5))
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .hhCard(.compact)
    }

    private func quickStorageRow(name: String, help: String, icon: String, freeBytes: UInt64?,
                                 totalBytes: UInt64? = nil, estimatedTotal: Bool = false,
                                 usedFraction: Double?, host: HHDiskTint.Host = .mac) -> some View {
        let capacity = capacityAmountsText(freeBytes: freeBytes, totalBytes: totalBytes)
        let amounts = estimatedTotal && totalBytes != nil ? "\(capacity) est." : capacity
        let detail = usedFraction.map { "\(amounts) · \(HogFormat.percent($0)) used" } ?? amounts
        return VStack(alignment: .leading, spacing: 2) {
            HStack {
                Image(systemName: icon)
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(name)
                    .font(.system(size: 9, weight: .medium))
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(help)
                Spacer()
                Text(detail)
                    .font(.system(size: 9, weight: .semibold).monospacedDigit())
                    .foregroundStyle(usedFraction == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                    .fixedSize(horizontal: true, vertical: false)
            }
            compactBar(fraction: usedFraction ?? 0,
                       tint: usedFraction.map { HHDiskTint.color(usedFraction: $0, host: host) } ?? .clear, height: 3.5)
        }
    }

    // MARK: - Activity Section

    private var internalCapacityText: String {
        // The reading is pending until the first sample, which is a different
        // thing from a volume that cannot be read.
        guard let diskSpace = store.diskSpace else { return "Reading…" }
        return capacityAmountsText(freeBytes: diskSpace.freeBytes, totalBytes: diskSpace.totalBytes)
    }

    /// Internal plus one card per mounted drive, each card under the drive's
    /// own name.  No card is keyed to a fixed drive name, so a Mac with no
    /// Time Machine destination - or a backup volume that is renamed or
    /// repurposed - shows exactly the drives it actually has, and nothing
    /// reads "Not identified" for a drive that is simply gone.
    private var mountedDrivePageSize: Int {
        isQuickView ? 3 : 5
    }

    private static func mountedDrivePageCount(count: Int, pageSize: Int) -> Int {
        max(1, (count + pageSize - 1) / pageSize)
    }

    private var mountedDrivePageCount: Int {
        Self.mountedDrivePageCount(count: mountedDrives.rows.count, pageSize: mountedDrivePageSize)
    }

    static func clampedMountedDrivePage(_ page: Int, count: Int, pageSize: Int = 5) -> Int {
        min(max(0, page), mountedDrivePageCount(count: count, pageSize: pageSize) - 1)
    }

    private var currentMountedDrivePage: Int {
        Self.clampedMountedDrivePage(mountedDrivePage, count: mountedDrives.rows.count, pageSize: mountedDrivePageSize)
    }

    private var mountedDrivePageStart: Int {
        currentMountedDrivePage * mountedDrivePageSize
    }

    private var pagedMountedDrives: [MountedDriveUsage] {
        Array(mountedDrives.rows.dropFirst(mountedDrivePageStart).prefix(mountedDrivePageSize))
    }

    /// Paging when there are more drives than fit.  Compact is the Overview and
    /// drop-down column: chevrons at mini size and a 9-point label, sized to
    /// the column's own text.
    @ViewBuilder private func mountedDrivePageControls(compact: Bool) -> some View {
        if mountedDrivePageCount > 1 {
            HStack {
                drivePageButton(compact ? "Previous Drives" : "Previous", systemImage: "chevron.left",
                                compact: compact, disabled: currentMountedDrivePage == 0) {
                    mountedDrivePage = currentMountedDrivePage - 1
                }
                Spacer()
                let lastDrive = min(mountedDrivePageStart + mountedDrivePageSize, mountedDrives.rows.count)
                Text("Drives \(mountedDrivePageStart + 1)–\(lastDrive) of \(mountedDrives.rows.count)")
                    .font(compact ? .system(size: 9) : .caption).foregroundStyle(.secondary)
                Spacer()
                drivePageButton(compact ? "Next Drives" : "Next", systemImage: "chevron.right",
                                compact: compact, disabled: currentMountedDrivePage == mountedDrivePageCount - 1) {
                    mountedDrivePage = currentMountedDrivePage + 1
                }
            }
            .buttonStyle(.borderless)
        }
    }

    @ViewBuilder
    private func drivePageButton(_ title: String, systemImage: String, compact: Bool, disabled: Bool,
                                 action: @escaping () -> Void) -> some View {
        if compact {
            Button(title, systemImage: systemImage, action: action)
                .labelStyle(.iconOnly)
                .controlSize(.mini)
                .help(title)
                .disabled(disabled)
        } else {
            Button(title, action: action)
                .disabled(disabled)
        }
    }

    private var capacityCards: some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 8, alignment: .top), count: 3)
        return VStack(alignment: .leading, spacing: 8) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 8) {
                capacityCard("Internal", value: internalCapacityText,
                             percent: store.diskSpace.map { $0.usedFraction * 100 })
                ForEach(pagedMountedDrives) { drive in
                    capacityCard(drive.name, value: capacityAmountsText(drive), percent: drive.usedPercent)
                }
                if mountedDrives.rows.isEmpty, !driveReadAttempted || mountedDrives.isRefreshing {
                    capacityCard("External", value: "Reading…", percent: nil)
                }
            }
            mountedDrivePageControls(compact: false)
        }
    }

    /// The mounted volumes, each with the path it is mounted at.
    ///
    /// The prior layout listed the drives with their mount paths and a
    /// severity bar.  The redesigned panel shows capacity cards only, so a
    /// drive that was nearly full looked the same as one with room to spare,
    /// and the path a drive was mounted at was hidden in a tooltip.
    private var mountedDriveList: some View {
        let drives = StorageDriveList.rows(boot: store.diskSpace, external: mountedDrives.rows)
        return Group {
            if !drives.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HHSectionHeader("Mounted Drives")
                    ForEach(drives) { drive in
                        mountedDriveRow(drive)
                    }
                }
            }
        }
    }

    private func mountedDriveRow(_ drive: MountedDriveUsage) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Label(drive.name, systemImage: drive.path == "/" ? "internaldrive" : "externaldrive")
                    .font(.system(size: 11, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(drive.usedPercent.map { String(format: "%.0f%% used", $0) } ?? "unavailable")
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.primary)
            }
            Text(drive.path)
                .font(.system(size: 9, design: .monospaced))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            if let percent = drive.usedPercent {
                ProgressView(value: percent, total: 100)
                    .tint(HHDiskTint.color(usedFraction: percent / 100))
            }
            Text(capacityAmountsText(drive))
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hhCard(.regular)
        .help(drive.path)
    }

    private func capacityAmountsText(_ drive: MountedDriveUsage) -> String {
        capacityAmountsText(freeBytes: drive.availableBytes.map { UInt64($0) },
                            totalBytes: drive.totalBytes.map { UInt64($0) })
    }

    private func capacityAmountsText(freeBytes: UInt64?, totalBytes: UInt64?) -> String {
        guard let freeBytes else { return "Unavailable" }
        let free = "\(HogFormat.memory(freeBytes)) free"
        guard let totalBytes else { return free }
        return "\(free) of \(HogFormat.memory(totalBytes))"
    }

    private func capacityCard(_ title: String, value: String, percent: Double?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
            VStack(alignment: .leading, spacing: 2) {
                Text(value).lineLimit(2)
                if let percent {
                    Text("\(HogFormat.percent(percent / 100)) used")
                }
            }
            .font(.system(size: 10))
            .foregroundStyle(.secondary)
            if let percent {
                ProgressView(value: percent, total: 100)
                    .tint(HHDiskTint.color(usedFraction: percent / 100))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 62, alignment: .topLeading)
        .hhCard(.regular)
    }

    var body: some View {
        Group {
            if isQuickView { quickView }
            else { dashboard }
        }
        .preferredColorScheme(store.appearance.colorScheme)
        .task(id: selectedTab.rawValue + hostScope.rawValue) {
            while !Task.isCancelled {
                let storageForeground = !isQuickView && selectedTab == .storage && hostScope == .mac
                await directoryUsage.refreshIfNeeded(background: !storageForeground)
                // Background pauses leave `nextAttempt` in the past, so the raw delay
                // collapses to a second and this loop spins.  Match the idle floor.
                let delay = storageForeground ? directoryUsage.nextRefreshDelay
                                              : max(15, directoryUsage.nextRefreshDelay)
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { break }
            }
        }
        .task {
            while !Task.isCancelled {
                await mountedDrives.refresh()
                driveReadAttempted = true
                do { try await Task.sleep(for: .seconds(60)) }
                catch { break }
            }
        }
        .onChange(of: mountedDrives.rows.count) { _ in
            mountedDrivePage = currentMountedDrivePage
        }
        .onChange(of: selectedTab) { tab in
            if tab == .storage { hasVisitedStorage = true }
            if tab == .network { hasVisitedNetwork = true }
        }
        .onAppear {
            store.registerPanelVisible(panelInstanceId)
            // The server readings are the store's own business: it polls
            // whenever a host is configured, so the strip is never stale and
            // nothing depends on this view's lifetime.
            store.maintain.refresh()
        }
        .onDisappear {
            store.unregisterPanelVisible(panelInstanceId)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(panelAccessibilityLabel)
        .alert(
            pendingQuit.map { "Quit \($0.name)?" } ?? "Quit Process?",
            isPresented: Binding(
                get: { pendingQuit != nil },
                set: { if !$0 { pendingQuit = nil } }
            )
        ) {
            Button("Cancel", role: .cancel) { pendingQuit = nil }
            Button("Quit") {
                if let row = pendingQuit { store.quit(row, force: false) }
                pendingQuit = nil
            }
            Button("Force Quit", role: .destructive) {
                if let row = pendingQuit { store.quit(row, force: true) }
                pendingQuit = nil
            }
        } message: {
            Text(quitMessage)
        }
    }

    // MARK: - Metrics

    /// The menu-bar quick view has a fixed width and a content-fitting height.  It is twice as wide as it once was so the Mac sits on the left half and the server on the right half of every section.
    static let panelWidth: CGFloat = 720
    /// The maximum expected quick-view height for the consolidated menu bar
    /// window with graphical CPU meters, RAM, storage of all kinds and alerts.
    static let panelHeight: CGFloat = 640
    /// The summary's height in the measured fallback, when the fixed
    /// quick-view content would overrun the 640pt frame.  Worst-case
    /// content measures about 715pt (five drives on a page, three flagged
    /// issues, feedback shown), of which the summary is about 345pt;
    /// capping it at 220pt leaves the panel near 590pt, with margin for
    /// longer flagged messages.  The common case never sees this cap.
    static let quickViewSummaryFallbackHeight: CGFloat = 220
    static let dashboardWidth: CGFloat = 900
    static let dashboardHeight: CGFloat = 700
    static let dashboardMinimumWidth: CGFloat = 860
    static let inset: CGFloat = 14
    /// What is left of the panel once the inset is taken off both sides.
    static var contentWidth: CGFloat { panelWidth - inset * 2 }

    /// What the panel is showing, for screen readers.
    private var panelAccessibilityLabel: String {
        if isQuickView { return "Hog Hunter — quick view" }
        if selectedTab == .overview { return "Hog Hunter — overview of both hosts" }
        if hostScope == .server {
            switch selectedTab {
            case .overview: return "Hog Hunter — server overview"
            case .activity, .network: return "Hog Hunter — server status"
            case .storage: return "Hog Hunter — server storage"
            case .maintenance: return "Hog Hunter — server maintenance"
            }
        }
        switch selectedTab {
        case .overview: return "Hog Hunter — overview"
        case .activity: return "Hog Hunter — top processes"
        case .storage: return "Hog Hunter — storage and disk cleaner"
        case .maintenance: return "Hog Hunter — maintenance"
        case .network: return "Hog Hunter — network activity"
        }
    }

    private var quitMessage: String {
        guard let row = pendingQuit else { return "" }
        let count = max(1, row.keys.count)
        let included = count == 1
            ? "1 process is included."
            : "\(count) processes are included."
        let forced = count == 1
            ? "Force Quit ends 1 process immediately.\u{00A0} Unsaved work is lost."
            : "Force Quit ends \(count) processes immediately.\u{00A0} Unsaved work is lost."
        return "Asks \(row.name) to quit.\u{00A0} It may show a save prompt or refuse.\u{00A0} \(included)"
            + "\n\n" + forced
    }

    /// Settings dropdown menu using the standard gear icon.  Holds Settings,
    /// Activity Monitor, Launch at Login, and Quit.
    ///
    /// There is no attach/detach entry any more.  Detaching put a second copy
    /// of the same readings in a floating window beside a dashboard window
    /// that already showed them, so the small window had no reason to exist
    /// on its own; the dashboard opens from the menu bar window instead.
    private var settingsMenu: some View {
        Menu {
            Button("Settings…") {
                openSettingsWindow()
            }
            Button("Activity Monitor") {
                HogActions.openActivityMonitor()
            }
            Divider()
            Toggle("Launch at Login", isOn: Binding(
                get: { store.launchesAtLogin },
                set: { _ in store.toggleLoginItem() }
            ))
            Divider()
            Button("Quit Hog Hunter") {
                NSApp.terminate(nil)
            }
        } label: {
            Image(systemName: "gearshape")
                .font(.system(size: 17))
                .foregroundStyle(.primary)
                .frame(width: 28, height: 28)
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Settings and options")
        .accessibilityLabel("Settings and options")
    }

    private func openSettingsWindow() {
        if NSApp.activationPolicy() != .regular { NSApp.setActivationPolicy(.regular) }
        NSApp.activate(ignoringOtherApps: true)
        // openSettings() from Environment sometimes fails for accessory apps.
        // sendAction is the robust fallback.
        NSApp.sendAction(Selector("showSettingsWindow:"), to: nil, from: nil)
        openSettings()
        // The scene builds its window asynchronously, so the "already
        // open? come forward" pass has to be retried, not run once.
        HogActions.scheduleFrontSettingsWindow()
    }

    // MARK: - Server

    // MARK: - Meters

    // The Mac's headline tiles: the same `HHMetricTile` the server page
    // uses, with the same titles, value format and caption line.

    private var macCpuTile: some View {
        let cores = store.pulse.coreCount
        return HHMetricTile(
            title: "CPU",
            value: store.hasBaseline ? String(format: "%.0f%%", store.pulse.cpuPercent) : nil,
            caption: store.hasBaseline ? "\(cores) cores · Last 30 min" : "\(cores) cores · \(HHReadingText.measuring)",
            help: "Whole-Mac CPU over the last 30 minutes.\u{00A0} \(store.pulse.readableProcessCount) readable processes."
        ) {
            CpuHistoryChartView(history: store.cpuMinuteHistory, height: 30)
        }
    }

    private var macMemoryTile: some View {
        HHMetricTile(
            title: "Memory",
            value: store.pulse.memoryUsedBytes > 0 ? String(format: "%.0f%%", store.pulse.memoryPercent) : nil,
            caption: store.pulse.memoryUsedBytes > 0
                ? "\(HogFormat.memory(store.pulse.memoryUsedBytes)) of \(HogFormat.memory(store.pulse.totalMemoryBytes))"
                : "\(HogFormat.memory(store.pulse.totalMemoryBytes)) total",
            accessibilityValue: store.memoryCaption
        ) {
            HHBar(fraction: store.pulse.memoryPercent / 100, tint: Severity.forPressure(store.pulse.pressure).color)
        }
    }

    private var macSwapTile: some View {
        let used = store.pulse.swapUsedBytes
        let total = store.pulse.swapTotalBytes
        let fraction = total > 0 ? Double(used) / Double(total) : 0
        return HHMetricTile(
            title: "Swap",
            value: String(format: "%.0f%%", fraction * 100),
            caption: "\(HogFormat.memory(used)) of \(HogFormat.memory(total)) swapped"
        ) {
            HHBar(fraction: fraction, tint: Severity.forPressure(store.pulse.pressure).color)
        }
    }

    /// Empty when there is nothing to say, so the row collapses instead of
    /// reserving an empty band under the meter.
    @ViewBuilder
    private func pillRow(_ pills: [Pill]) -> some View {
        if !pills.isEmpty {
            WrappingHStack(spacing: 4, lineSpacing: 4) {
                ForEach(pills, id: \.text) { pill in
                    MeterPill(text: pill.text, severity: pill.severity, help: pill.help)
                }
            }
        }
    }

    private struct Pill {
        var text: String
        var severity: Severity
        var help: String
    }

    /// Swap and memory pressure: both are statements about RAM.
    private var memoryPills: [Pill] {
        var out: [Pill] = []
        // The Swap tile already says this whenever the Mac reports a swap
        // total, so the pill only speaks when the tile is not drawn.
        if store.pulse.swapUsedBytes > 0 && store.pulse.swapTotalBytes == 0 {
            out.append(Pill(
                text: "\(HogFormat.memory(store.pulse.swapUsedBytes)) Swapped",
                severity: Severity.forPressure(store.pulse.pressure),
                help: "Memory the Mac has written to disk because RAM ran short."
            ))
        }
        if store.pulse.pressure != .unknown {
            out.append(Pill(
                text: "Pressure \(store.pulse.pressure.displayLabel)",
                severity: Severity.forPressure(store.pulse.pressure),
                help: "How hard the Mac is working to find free memory."
            ))
        }
        // Battery came in with #50 and stays exactly where it was.  Thermal
        // used to live here too and does not any more: it moved to
        // `thermalPills` under CPU, because `ProcessInfo.thermalState` is a
        // machine-wide die reading rather than anything about RAM.
        if let pct = store.pulse.batteryPercent {
            let isCharging = store.pulse.isCharging ?? false
            let isBattery = store.pulse.powerSource == "Battery Power"
            let severity: Severity = pct <= 20 ? .hot : (pct <= 40 ? .elevated : .calm)
            let icon = isCharging ? "⚡ " : ""
            let text = "\(icon)\(pct)% Battery"
            out.append(Pill(
                text: text,
                severity: severity,
                help: isCharging ? "Charging (\(pct)%)." : isBattery
                    ? "Running on battery (\(pct)%).\u{00A0} High CPU processes increase discharge rate."
                    : "Battery at \(pct)%."
            ))
        }
        return out
    }

    /// Thermal state sits under CPU, not Memory.  `ProcessInfo.thermalState` is
    /// a single machine-wide reading of the SoC die, so it has nothing to do
    /// with RAM -- what it predicts is clock throttling, which is what the CPU
    /// meter above it is measuring.
    private var thermalPills: [Pill] {
        return [Pill(
            text: "Thermal \(Self.thermalLabel(store.pulse.thermalState))",
            severity: Self.thermalSeverity(store.pulse.thermalState),
            help: "How hot the CPU and GPU are running.\u{00A0} macOS slows the machine down when this stays high."
        )]
    }

    private static func thermalLabel(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    private static func thermalSeverity(_ state: ProcessInfo.ThermalState) -> Severity {
        switch state {
        case .nominal, .fair: return .calm
        case .serious: return .elevated
        case .critical: return .hot
        @unknown default: return .calm
        }
    }

    private var captions: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let attributed = store.attributionCaption {
                Text(attributed)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !store.hasBaseline {
                Text("Measuring…\u{00A0} The first CPU reading needs two samples.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let swapping = store.swapRateCaption {
                Text(swapping)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }
            if let notice = store.lastNotice {
                Text(notice)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = store.lastError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let error = store.historyError {
                Text(error)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - Controls

    /// The control row: three labeled groups (TIME / SHOW / SORT) distributed
    /// evenly across the row, with the sort-direction arrow pinned to the
    /// far right.
    ///
    /// Each group uses `SegmentedToggleGroup` instead of a stock segmented
    /// `Picker`.  A stock segmented picker pads every segment to the widest
    /// one, which makes short labels like "Now" feel hollow inside the row
    /// and wastes the room "Past 24 Hours" needs.  The custom group gives
    /// every segment the same L/R internal padding (8 pt) so the spacing
    /// feels even, lets "Now" stay narrower than its neighbours, and lets
    /// the three groups sit on equal ground across the row.
    private var controls: some View {
        HStack(alignment: .bottom, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Time")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                SegmentedToggleGroup(
                    options: TimeWindow.allCases,
                    label: { Text($0.rawValue) },
                    selection: $store.window
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Show")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                SegmentedToggleGroup(
                    options: HogGrouping.allCases,
                    label: { Text($0.rawValue) },
                    selection: $store.grouping
                )
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Sort")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundStyle(.secondary)
                SegmentedToggleGroup(
                    options: HogSort.allCases,
                    label: { Text($0.rawValue) },
                    selection: $store.sort
                )
            }

            // The row sits in the Top Processes heading's trailing slot, the
            // place the server's Sort control sits, so it packs to the right
            // with the sort-direction arrow last.
            MacSortDirectionButton(ascending: $store.sortAscending)
                .padding(.bottom, 4)
        }
    }

    // MARK: - Rows

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 4) {
                if store.rows.isEmpty {
                    Text(emptyMessage)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .padding(.top, 24)
                }
                ForEach(store.rows) { row in
                    HogRowView(
                        row: row,
                        scale: store.cpuScale,
                        coreCount: store.pulse.coreCount,
                        store: store,
                        sort: store.sort,
                        requestQuit: { pendingQuit = $0 }
                    )
                }
            }
        }
    }

    private var emptyMessage: String {
        if store.isReadingHistory { return "Reading history…" }
        if !store.hasBaseline { return HHReadingText.measuring }
        if store.window == .now { return "Nothing heavy right now." }
        return "No history yet.\u{00A0} Leave Hog Hunter open to build it."
    }

    // MARK: - Footer

    /// Bottom of the pop up window: attribution/coverage note left-aligned and
    /// CPU core relation right-aligned on the same line to save vertical space.
    private var footer: some View {
        HStack(alignment: .firstTextBaseline) {
            Text(store.coverageNote)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(store.scaleLegend)
                .font(.system(size: 10.5))
                .foregroundStyle(.secondary)
        }
    }
}

private struct MacSortDirectionButton: View {
    @Binding var ascending: Bool

    var body: some View {
        Button {
            ascending.toggle()
        } label: {
            Image(systemName: ascending ? "arrow.up" : "arrow.down")
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(.primary)
                .frame(width: 22, height: 21)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .shadow(color: .black.opacity(0.06), radius: 1, y: 0.5)
                )
        }
        .buttonStyle(.plain)
        .help(ascending ? "Lowest First Among the Top \(HogStore.rowLimit)" : "Highest First Among the Top \(HogStore.rowLimit)")
        .accessibilityLabel("Change Sort Direction for the Top \(HogStore.rowLimit) Mac Results")
        .accessibilityValue(ascending ? "Lowest First" : "Highest First")
    }
}

/// Both surfaces use separate, full-height Activity lists for each host.
private struct CompactActivityLists: View {
    @EnvironmentObject private var store: HogStore
    @ObservedObject var vps: VPSStatusStore
    var isOverview: Bool
    @AppStorage(ServerProcessRank.preferenceKey) private var serverRank: ServerProcessRank = .cpu

    @State private var processSample: ProcessSampleReport?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HHSectionHeader("Activity", systemImage: "chart.bar.xaxis", density: .compact) {
                if vps.configuredHost.isEmpty {
                    ServerControlOutcomeView(control: store.serverControl, compact: true)
                }
            }
            HStack(alignment: .top, spacing: 6) {
                macColumn
                if !vps.configuredHost.isEmpty {
                    serverColumn
                }
            }
            .frame(maxHeight: .infinity, alignment: .topLeading)
        }
        .sheet(item: $processSample) { ProcessSampleReportView(report: $0) }
    }

    private var macColumn: some View {
        activityColumn(
            title: "Mac", symbol: "laptopcomputer", scope: store.window.rawValue
        ) {
            if store.lastNotice != nil || store.lastError != nil {
                ActivityActionFeedbackButton(title: "Mac Action Feedback", notice: store.lastNotice, error: store.lastError)
            }
            Picker("Sort Mac Activity By", selection: $store.sort) {
                ForEach(HogSort.allCases) { sort in
                    Text(sort.rawValue).tag(sort)
                }
            }
            MacSortDirectionButton(ascending: $store.sortAscending)
        } rows: {
            if store.isReadingHistory {
                emptyMessage("Reading history…")
            } else if store.rows.isEmpty {
                emptyMessage(store.hasBaseline ? "Nothing heavy in this reading." : HHReadingText.measuring)
            }
            ForEach(store.rows) { row in
                HStack(spacing: 5) {
                    processName(row.name)
                    if row.isTamed {
                        Image(systemName: "speedometer")
                            .accessibilityLabel("Tamed")
                            .help("Tamed")
                    }
                    Spacer(minLength: 2)
                    readings(
                        cpu: HogFormat.cpu(row.cpuPercent, scale: store.cpuScale, coreCount: store.pulse.coreCount),
                        memory: HogFormat.memory(row.memoryBytes),
                        memoryFirst: store.sort == .memory,
                        highCPU: row.cpuPercent.isFinite && row.cpuPercent >= 100
                    )
                    MacProcessActions(row: row, store: store, presentation: .quickView,
                                      showSample: { processSample = $0 }) { EmptyView() }
                }
            }
        }
    }

    private var serverColumn: some View {
        let processes = serverRank.sorted(vps.snapshot?.processes ?? [])
        let readingIsStale = vps.isStale || vps.lastReadError != nil
            || CompanionServerStatus.readingState(generatedAt: vps.snapshot?.generatedAtDate, now: .now) != .ok
        return activityColumn(title: "Server", symbol: "server.rack") {
            ServerControlOutcomeView(control: store.serverControl, compact: true)
            Picker("Sort Server Activity By", selection: $serverRank) {
                Text("CPU").tag(ServerProcessRank.cpu)
                Text("Memory").tag(ServerProcessRank.memory)
            }
        } rows: {
            if processes.isEmpty {
                emptyMessage(vps.snapshot == nil
                             ? (vps.isLoading ? HHReadingText.reading : HHReadingText.none)
                             : "No processes in the server’s latest reading.")
            }
            ForEach(processes) { process in
                HStack(spacing: 5) {
                    processName(process.name)
                    if let container = process.container, !container.isEmpty {
                        Text(container)
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .help(container)
                    }
                    if let reason = process.protectionReason, !reason.isEmpty {
                        Image(systemName: "lock")
                            .accessibilityLabel("Protected: \(reason)")
                            .help(reason)
                    } else if process.isTamed {
                        Image(systemName: "speedometer")
                            .accessibilityLabel("Tamed")
                            .help("Tamed")
                    }
                    Spacer(minLength: 2)
                    // Scaled by the server's own cores; the high-CPU mark
                    // stays on the raw per-core value, as the Mac column's does.
                    readings(
                        cpu: HogFormat.serverCpu(process.cpuPercent, scale: store.cpuScale, cores: serverCores) ?? "—",
                        memory: process.memoryBytes.flatMap { $0 >= 0 ? HogFormat.memory(UInt64($0)) : nil } ?? "—",
                        memoryFirst: serverRank == .memory,
                        highCPU: process.cpuPercent.isFinite && process.cpuPercent >= 100,
                        cpuHelp: HogFormat.serverCpuHelp(process.cpuPercent, scale: store.cpuScale, cores: serverCores)
                    )
                    ServerProcessActions(process: process, host: vps.configuredHost,
                                         control: store.serverControl, maintenance: store.serverMaintenance,
                                         showsStopButton: true, readingIsStale: readingIsStale,
                                         menuSize: .compact,
                                         didAct: { vps.fetch(force: true) },
                                         showSample: { processSample = $0 })
                }
            }
        }
    }

    private func activityColumn<SortControl: View, Rows: View>(
        title: String, symbol: String, scope: String? = nil,
        @ViewBuilder sortControl: () -> SortControl,
        @ViewBuilder rows: () -> Rows
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Label(title, systemImage: symbol)
                    .font(.system(size: 10, weight: .semibold))
                if let scope {
                    Text(scope).foregroundStyle(.secondary)
                }
                Spacer(minLength: 3)
                sortControl()
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(isOverview ? .small : .mini)
                    .fixedSize()
            }
            .font(.system(size: 9))
            .frame(minHeight: 21)
            ScrollView(.vertical) {
                LazyVStack(alignment: .leading, spacing: 3, content: rows)
            }
            .accessibilityLabel("\(title) Activity")
        }
        .padding(5)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
    }

    private func processName(_ name: String) -> some View {
        Text(name)
            .font(.system(size: 9.5, weight: .medium))
            .lineLimit(1)
            .layoutPriority(1)
            .help(name)
    }

    private func emptyMessage(_ message: String) -> some View {
        Text(message)
            .font(.system(size: 9.5))
            .foregroundStyle(.secondary)
    }

    /// The server's own core count, which Per Machine divides server rows
    /// by.  Nil when the reading does not say; never the Mac's count.
    private var serverCores: Int? {
        guard let cores = vps.snapshot?.cpu?.cores, cores > 0 else { return nil }
        return cores
    }

    private func readings(cpu: String, memory: String, memoryFirst: Bool, highCPU: Bool,
                          cpuHelp: String? = nil) -> some View {
        HStack(spacing: 4) {
            if highCPU {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(Severity.elevated.color)
                    .help("Using a full CPU core or more")
                    .accessibilityLabel("High CPU")
            }
            Text(cpu)
                .fontWeight(memoryFirst ? .regular : .semibold)
                .foregroundStyle(memoryFirst ? .secondary : .primary)
                .help(cpuHelp ?? "")
                .accessibilityLabel(cpu == "—" ? "CPU unavailable" : "\(cpu) CPU")
            Text(memory)
                .fontWeight(memoryFirst ? .semibold : .regular)
                .foregroundStyle(memoryFirst ? .primary : .secondary)
                .accessibilityLabel(memory == "—" ? "Memory unavailable" : "\(memory) memory")
        }
        .font(.system(size: 9).monospacedDigit())
        .fixedSize()
    }
}

/// One row of the activity list: the app's name, the CPU it is using, and
/// the memory it is holding.
///
/// Both numbers, because the old row carried only CPU, so the apps that
/// were holding memory without burning CPU looked idle.
struct HogActivityRow: View {
    let name: String
    let cpuText: String
    let memoryText: String

    /// What a screen reader says for the row.
    var accessibilityLabel: String {
        "\(name), CPU \(cpuText), Memory \(memoryText)"
    }

    var body: some View {
        HStack(spacing: 6) {
            Text(name).lineLimit(1)
            Spacer(minLength: 4)
            Text(cpuText)
            Text(memoryText)
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// The outline of the Hog Hunter panel.  When docked to the menu bar, the top
/// edge features a smooth curved triangular beak (anchor notch) pointing up to
/// touch the menu bar item, with the shoulders inset by 8 pt.  When detached,
/// it draws a standard rounded rectangle.
struct DockedPanelShape: Shape {
    var beakX: CGFloat
    var isDocked: Bool
    var cornerRadius: CGFloat = 10
    var beakHeight: CGFloat = 8
    var beakHalfWidth: CGFloat = 14

    var animatableData: CGFloat {
        get { beakX }
        set { beakX = newValue }
    }

    func path(in rect: CGRect) -> Path {
        guard isDocked else {
            return Path(roundedRect: rect, cornerRadius: cornerRadius)
        }
        var path = Path()
        let minX = rect.minX + cornerRadius + beakHalfWidth + 4
        let maxX = rect.maxX - cornerRadius - beakHalfWidth - 4
        let bx = min(max(beakX, minX), maxX)
        let topY = rect.minY + beakHeight

        // Top edge left segment: starts at corner
        path.move(to: CGPoint(x: rect.minX + cornerRadius, y: topY))

        // Line to left base of beak
        path.addLine(to: CGPoint(x: bx - beakHalfWidth, y: topY))

        // Smooth curve up to rounded apex of beak
        path.addCurve(
            to: CGPoint(x: bx, y: rect.minY),
            control1: CGPoint(x: bx - beakHalfWidth * 0.5, y: topY),
            control2: CGPoint(x: bx - beakHalfWidth * 0.2, y: rect.minY)
        )

        // Smooth curve down from apex to right base of beak
        path.addCurve(
            to: CGPoint(x: bx + beakHalfWidth, y: topY),
            control1: CGPoint(x: bx + beakHalfWidth * 0.2, y: rect.minY),
            control2: CGPoint(x: bx + beakHalfWidth * 0.5, y: topY)
        )

        // Line to top right corner
        path.addLine(to: CGPoint(x: rect.maxX - cornerRadius, y: topY))

        // Top right rounded corner
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: topY),
                    tangent2End: CGPoint(x: rect.maxX, y: topY + cornerRadius),
                    radius: cornerRadius)

        // Right edge
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - cornerRadius))

        // Bottom right rounded corner
        path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.maxX - cornerRadius, y: rect.maxY),
                    radius: cornerRadius)

        // Bottom edge
        path.addLine(to: CGPoint(x: rect.minX + cornerRadius, y: rect.maxY))

        // Bottom left rounded corner
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                    tangent2End: CGPoint(x: rect.minX, y: rect.maxY - cornerRadius),
                    radius: cornerRadius)

        // Left edge
        path.addLine(to: CGPoint(x: rect.minX, y: topY + cornerRadius))

        // Top left rounded corner
        path.addArc(tangent1End: CGPoint(x: rect.minX, y: topY),
                    tangent2End: CGPoint(x: rect.minX + cornerRadius, y: topY),
                    radius: cornerRadius)

        path.closeSubpath()
        return path
    }
}

/// Locates the horizontal coordinate of the menu bar status item relative to the
/// window frame so the anchor beak points directly at Hog Hunter's logo and % in the menu bar.
struct MenuBarAnchorFinder: NSViewRepresentable {
    var onPosition: (CGFloat) -> Void

    func makeNSView(context: Context) -> MenuBarAnchorView {
        let view = MenuBarAnchorView()
        view.onPosition = onPosition
        return view
    }

    func updateNSView(_ nsView: MenuBarAnchorView, context: Context) {
        nsView.onPosition = onPosition
    }
}

final class MenuBarAnchorView: NSView {
    var onPosition: ((CGFloat) -> Void)?
    private var moveObserver: NSObjectProtocol?
    private var lastReportedX: CGFloat?
    /// The origin the view last asked the window to take.
    ///
    /// The move notification arrives after the move, on the main queue, so a
    /// flag cleared straight after the move would always read as false by the
    /// time the notification is handled.  The origin is what tells the
    /// observer apart: the window sitting at the origin the view asked for is
    /// the view's own move and starts no new pass.
    private var requestedOrigin: NSPoint?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let observer = moveObserver {
            NotificationCenter.default.removeObserver(observer)
            moveObserver = nil
        }
        guard let window = self.window else { return }

        // Configure window transparency so the triangular beak and rounded
        // corners are transparent outside the DockedPanelShape, connecting
        // seamlessly to the menu bar status button like CodeCaps.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true

        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            guard let self, let window = self.window else { return }
            if let requested = self.requestedOrigin {
                if window.frame.origin == requested {
                    // The move this view made itself.  The anchor for the new
                    // position was reported when the move was made, so the
                    // notification starts no new pass.
                    self.requestedOrigin = nil
                    return
                }
                // The window did not take the origin the view asked for.  The
                // request stays, so the view does not ask for the same place
                // again, and the pass below works out the anchor for where
                // the window actually is.
            }
            self.resolveAnchor()
        }

        resolveAnchor()
        DispatchQueue.main.async { [weak self] in
            self?.resolveAnchor()
        }
    }

    deinit {
        if let observer = moveObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func resolveAnchor() {
        guard let window = self.window, window.frame.width > 0 else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        let winW = window.frame.width
        let anchor = Self.findStatusItemMidX()

        // The window hangs under the menu bar item.  Put the middle of the
        // window under the middle of the item, so the window sits centered on
        // the button instead of hanging off one side of it.  The beak keeps
        // pointing at the item either way.  Only an item that was positively
        // identified as ours may move the window: a guess may belong to
        // another status item, and the window would hang under that one.
        if let anchor, anchor.matched {
            centerWindow(on: anchor.midX)
        }

        let winX = window.frame.origin.x

        let targetX: CGFloat
        if let itemMidX = anchor?.midX {
            let relX = itemMidX - winX
            // Verify relX is plausibly within or near the window
            if relX >= 20 && relX <= winW - 20 {
                targetX = relX
            } else {
                targetX = winW - 55
            }
        } else if let statusWindow = NSApp.windows.first(where: {
            $0.className.contains("StatusBar") && $0.frame.width < winW && $0.frame.origin.x > 0
        }) {
            let relX = statusWindow.frame.midX - winX
            if relX >= 20 && relX <= winW - 20 {
                targetX = relX
            } else {
                targetX = winW - 55
            }
        } else {
            // Default anchor position: Hog Hunter menu bar item sits on the right side
            // of the 620pt panel, ~55pt from the right edge.
            targetX = winW - 55
        }

        let minSafeX: CGFloat = 28
        let maxSafeX: CGFloat = winW - 28
        let clampedX = min(max(targetX, minSafeX), maxSafeX)

        if let last = lastReportedX, abs(last - clampedX) < 0.5 { return }
        lastReportedX = clampedX
        onPosition?(clampedX)
    }

    /// Moves the window so its middle sits under the menu bar item's middle.
    ///
    /// The item's position comes from the accessibility tree, the same place
    /// the beak gets its coordinate, so the beak and the window cannot
    /// disagree.  The window is kept on the screen it is already on.
    private func centerWindow(on itemMidX: CGFloat) {
        guard let window else { return }
        let frame = window.frame
        guard frame.width > 0 else { return }

        var targetX = itemMidX - frame.width / 2
        if let screen = NSScreen.screens.first(where: { $0.frame.intersects(frame) }) {
            let minX = screen.frame.minX + 8
            let maxX = screen.frame.maxX - frame.width - 8
            targetX = min(max(targetX, minX), max(minX, maxX))
        }
        let origin = NSPoint(x: targetX, y: frame.origin.y)
        guard abs(targetX - frame.origin.x) > 0.5 else { return }
        // The window did not take this origin last time; asking again would
        // only move it back and forth.
        guard requestedOrigin != origin else { return }

        requestedOrigin = origin
        window.setFrameOrigin(origin)
    }

    /// The middle of the menu bar status item, and whether that item was
    /// positively identified as Hog Hunter's own.
    ///
    /// The fallback below is the first extra menu bar item, which is a guess
    /// whenever the app carries more than one.  A guess is good enough for
    /// the beak, which only has to point at the menu bar, but the window is
    /// moved for an item that was positively identified and no other.
    static func findStatusItemMidX() -> (midX: CGFloat, matched: Bool)? {
        let pid = ProcessInfo.processInfo.processIdentifier
        let appAX = AXUIElementCreateApplication(pid)

        guard let extrasElement = axElement(appAX, attribute: "AXExtrasMenuBar") else {
            return nil
        }
        var childrenRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(extrasElement, kAXChildrenAttribute as CFString, &childrenRef) == .success,
              let rawChildren = childrenRef as? [AnyObject] else {
            return nil
        }
        // The array bridge checks only that this is an array; each element's
        // type is checked here.
        let children = rawChildren
            .filter { CFGetTypeID($0) == AXUIElementGetTypeID() }
            .map { $0 as! AXUIElement }
        guard !children.isEmpty else { return nil }

        for item in children {
            var titleRef: CFTypeRef?
            var title: String?
            if AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleRef) == .success,
               let str = titleRef as? String {
                title = str
            }

            if children.count == 1 || title == "Hog Hunter" || (title?.contains("Hog") ?? false),
               let midX = axMidX(of: item) {
                return (midX, true)
            }
        }

        // A guess: the first extra menu bar item, which is Hog Hunter's own
        // when it is the only one, and something else when it is not.
        if let first = children.first, let midX = axMidX(of: first) {
            return (midX, false)
        }

        return nil
    }

    /// `attribute` of `element` when it really is an `AXUIElement`.  A cast
    /// from `CFTypeRef` to a CoreFoundation type, `as!` or `as?`, is not
    /// checked at runtime, so the type ID is checked first and anything else
    /// is nil instead of undefined behaviour.
    private static func axElement(_ element: AXUIElement, attribute: String) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXUIElementGetTypeID() else {
            return nil
        }
        return (value as! AXUIElement)
    }

    /// The horizontal middle of `item`, or nil unless both its position and
    /// size come back as `AXValue`s of the right kind that unpack.
    private static func axMidX(of item: AXUIElement) -> CGFloat? {
        var point = CGPoint.zero
        var size = CGSize.zero
        guard let pos = axValue(item, attribute: kAXPositionAttribute, type: .cgPoint),
              AXValueGetValue(pos, .cgPoint, &point),
              let sz = axValue(item, attribute: kAXSizeAttribute, type: .cgSize),
              AXValueGetValue(sz, .cgSize, &size),
              size.width > 0 else {
            return nil
        }
        return point.x + size.width / 2.0
    }

    /// `attribute` of `item` when it really is an `AXValue` holding `type`.
    private static func axValue(_ item: AXUIElement, attribute: String, type: AXValueType) -> AXValue? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(item, attribute as CFString, &ref) == .success,
              let value = ref, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = value as! AXValue
        return AXValueGetType(axValue) == type ? axValue : nil
    }
}

