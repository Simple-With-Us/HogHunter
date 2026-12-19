import AppKit
import SwiftUI

/// The Settings window.  Every control writes the same UserDefaults key the
/// store reads, so a change here reaches the panel on the next run loop turn
/// without either side owning the other.
struct SettingsView: View {
    @EnvironmentObject private var store: HogStore

    @AppStorage(HogStore.Key.appearance) private var appearance = AppearanceChoice.light.rawValue

    /// The tab the window comes back to.  Stored, so Settings reopens where
    /// the owner left it instead of always on General; the iPhone opt-ins
    /// live on the seventh tab and should not need re-finding every time.
    @AppStorage(HogStore.Key.settingsTab) private var selectionRaw = SettingsTab.general.rawValue

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Quit lives in the content, not the window's toolbar.  A SwiftUI
            // Settings scene spends its whole title bar on the tab strip, so a
            // toolbar item here does not render as a button at all -- it falls
            // into the toolbar's overflow chevron, which is the one place a
            // button asking you to quit an app has no business hiding in.
            HStack {
                Spacer(minLength: 0)
                // No Cmd-Q here.  Claiming the app-wide quit shortcut inside a
                // settings window silently swallows it everywhere else in the
                // app, which is a much worse bug than the one it was papering
                // over.
                Button("Quit Hog Hunter") { NSApp.terminate(nil) }
                    .help("Quit Hog Hunter")
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)

            TabView(selection: Binding(
                get: { SettingsTab(rawValue: selectionRaw) ?? .general },
                set: { selectionRaw = $0.rawValue }
            )) {
            GeneralSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }
                .tag(SettingsTab.general)

            AlertsSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Alerts", systemImage: "bell")
                }
                .tag(SettingsTab.alerts)

            StartupSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Startup", systemImage: "power")
                }
                .tag(SettingsTab.startup)

            ThemeSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Theme", systemImage: "paintbrush")
                }
                .tag(SettingsTab.theme)

            CleanerSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Cleaner", systemImage: "sparkles")
                }
                .tag(SettingsTab.cleaner)

            MaintenanceSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Maintenance", systemImage: "wrench.and.screwdriver")
                }
                .tag(SettingsTab.maintenance)

            IPhoneSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("iPhone", systemImage: "iphone")
                }
                .tag(SettingsTab.iphone)

            AboutSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("About", systemImage: "info.circle")
                }
                .tag(SettingsTab.about)

            AdvancedSettingsTab()
                .environmentObject(store)
                .tabItem {
                    Label("Advanced", systemImage: "gearshape.2")
                }
                .tag(SettingsTab.advanced)
            }
            .padding(.top, 6)
        }
        .frame(width: SettingsView.windowWidth, height: SettingsView.windowHeight)
        // A stored value nobody recognises falls back to nil -- i.e. follow the Mac.
        .preferredColorScheme(AppearanceChoice(rawValue: appearance)?.colorScheme)
        .background(WindowActivator(role: .settings))
        .onAppear {
            WindowActivator.front()
            // A tab asked for before this window existed (the notification
            // had no subscriber yet) is picked up here.
            if let tab = HogActions.takePendingSettingsTab() { selectionRaw = tab.rawValue }
        }
        .onReceive(NotificationCenter.default.publisher(for: .selectSettingsTab)) { note in
            if let tab = note.object as? SettingsTab {
                selectionRaw = tab.rawValue
                _ = HogActions.takePendingSettingsTab()
            }
        }
    }

    static let selectSettingsTabNotification = NSNotification.Name("hoghunter.selectSettingsTab")
}

extension NSNotification.Name {
    static let selectSettingsTab = NSNotification.Name("hoghunter.selectSettingsTab")
}

extension SettingsView {

    /// Wide enough that nine tabs fit on one row without the labels truncating,
    /// and short enough that the shortest tab has no scroll bar.
    static let windowWidth: CGFloat = 800
    static let windowHeight: CGFloat = 460

    static var versionString: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "1"
        return "\(version) (\(build))"
    }
}

/// Selection identity for the Settings tabs.  Raw strings so the last tab
/// survives a relaunch; an unknown stored value falls back to General.
enum SettingsTab: String, CaseIterable {
    case general, alerts, startup, theme, cleaner, maintenance, iphone, about, advanced
}

// MARK: - General Tab

private struct GeneralSettingsTab: View {
    @EnvironmentObject private var store: HogStore

    @AppStorage(HogStore.Key.refreshInterval) private var refreshInterval: Double = 5
    @AppStorage(HogStore.Key.backgroundRefreshInterval) private var backgroundRefreshInterval: Double = 10
    @AppStorage(HogStore.Key.menuBarLabelMode) private var menuBarLabelMode = MenuBarLabelMode.historyBars.rawValue
    @AppStorage(HogStore.Key.showMenuBarIcon) private var showMenuBarIcon: Bool = false
    @AppStorage(HogStore.Key.showMenuBarPercent) private var showMenuBarPercent: Bool = true
    @AppStorage(HogStore.Key.cpuScale) private var cpuScale = CpuScale.perCore.rawValue
    @AppStorage(DashboardCpuChartStyle.preferenceKey) private var dashboardCpuChartStyle = DashboardCpuChartStyle.defaultStyle.rawValue
    @AppStorage(HogStore.Key.focusTameStrength) private var focusTameStrength = ProcessControl.TameStrength.strong.rawValue
    @AppStorage(HogStore.Key.focusPrioritizeStrength) private var focusPrioritizeStrength = ActivityFocus.Strength.mild.rawValue
    @AppStorage(HogStore.Key.focusDurationMinutes) private var focusDurationMinutes: Int = 0
    @AppStorage(HogStore.Key.focusRemindersEnabled) private var focusRemindersEnabled: Bool = true
    @AppStorage(HogStore.Key.focusReminderIntervalMinutes) private var focusReminderIntervalMinutes: Int = 30

    var body: some View {
        Form {
            Section("Refresh") {
                Picker("Active Refresh (When Open)", selection: $refreshInterval) {
                    Text("2 Seconds").tag(2.0)
                    Text("3 Seconds").tag(3.0)
                    Text("5 Seconds").tag(5.0)
                }

                Picker("Background Refresh (When Closed)", selection: $backgroundRefreshInterval) {
                    Text("5 Seconds").tag(5.0)
                    Text("10 Seconds").tag(10.0)
                    Text("15 Seconds").tag(15.0)
                    Text("30 Seconds").tag(30.0)
                }

                Text("Faster refresh when the panel is open keeps live numbers responsive.\u{00A0} A slower cadence in the background saves compute and battery while building history and serving the iPhone companion.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Menu Bar") {
                Picker("Menu Bar Shows", selection: $menuBarLabelMode) {
                    ForEach(MenuBarLabelMode.pickerOrder) { Text($0.displayLabel).tag($0.rawValue) }
                }

                Toggle("Show Percentage in Menu Bar", isOn: $showMenuBarPercent)
                Toggle("Show Hog Icon in Menu Bar", isOn: $showMenuBarIcon)
                Text("Turn off percentage and icon to show just the history bars or live sparkline in the menu bar.\u{00A0} When the icon is off, extra space is saved in crowded menu bars.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("CPU Display") {
                Picker("CPU History Chart", selection: $dashboardCpuChartStyle) {
                    ForEach(DashboardCpuChartStyle.allCases) { Text($0.displayLabel).tag($0.rawValue) }
                }
                .help("How the 30-minute CPU history draws in the drop-down, the dashboard and the server card.\u{00A0} The menu bar has its own setting.")

                Picker("CPU Scale", selection: $cpuScale) {
                    ForEach(CpuScale.allCases) {
                        Text($0.pickerLabel).tag($0.rawValue)
                    }
                }
                Text(scaleExplanation)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Tame & Prioritize") {
                Picker("Tame Strength", selection: $focusTameStrength) {
                    ForEach(ProcessControl.TameStrength.allCases, id: \.rawValue) { strength in
                        Text(strength.lead).tag(strength.rawValue)
                    }
                }
                .pickerStyle(.radioGroup)
                Text(tameStrengthDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Prioritize Strength", selection: $focusPrioritizeStrength) {
                    ForEach(ActivityFocus.Strength.allCases, id: \.rawValue) { strength in
                        Text(strength.lead).tag(strength.rawValue)
                    }
                }
                .pickerStyle(.radioGroup)
                Text(prioritizeStrengthDetail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Picker("Prioritize Duration", selection: $focusDurationMinutes) {
                    Text("No Limit").tag(0)
                    Text("15 Minutes").tag(15)
                    Text("30 Minutes").tag(30)
                    Text("45 Minutes").tag(45)
                    Text("60 Minutes").tag(60)
                    Text("90 Minutes").tag(90)
                    Text("120 Minutes").tag(120)
                }
                Text("No Limit runs until you stop it.\u{00A0} A limit ends the session on its own and puts every change back.\u{00A0} Thirty minutes is a suggested starting point — change it to whatever fits.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Toggle("Prioritize Reminders", isOn: $focusRemindersEnabled)
                if focusRemindersEnabled {
                    Stepper("Remind Every \(focusReminderIntervalMinutes) Minutes", value: $focusReminderIntervalMinutes, in: 5...120, step: 5)
                    Text("A reminder only asks whether to keep prioritizing or stop.\u{00A0} It never changes a process, and a new one never appears while one is already showing.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Text("Strength, duration and reminders are separate settings; changing one never changes the others.\u{00A0} A strength change applies the next time you use Tame or Prioritize — a process already changed keeps the strength it was changed with, and nothing is reapplied on its own.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                Text("Tame lowers a process's priority, and macOS does not let Hog Hunter raise it back:  only a privileged process can do that.\u{00A0} A tamed process stays slowed until it quits, and Restore Priority says plainly when it cannot put a process back.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }

    private var tameStrengthDetail: String {
        (ProcessControl.TameStrength(rawValue: focusTameStrength) ?? .strong).technicalDetail
    }

    private var prioritizeStrengthDetail: String {
        (ActivityFocus.Strength(rawValue: focusPrioritizeStrength) ?? .mild).technicalDetail
    }

    private var scaleExplanation: String {
        let vps = store.maintain.vpsStore
        let serverCores = vps.snapshot?.cpu?.cores ?? 0
        return CpuScale.explanation(
            CpuScale(rawValue: cpuScale) ?? .perCore,
            macCores: store.pulse.coreCount,
            serverCores: serverCores > 0 ? serverCores : nil,
            hasServer: !vps.configuredHost.isEmpty
        )
    }
}

// MARK: - Startup Tab

private struct StartupSettingsTab: View {
    @EnvironmentObject private var store: HogStore

    var body: some View {
        Form {
            Section("Startup") {
                // The same control the panel's footer used to carry, now with
                // room beside it to say what it does and to show a failure.
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Toggle("Launch at Login", isOn: Binding(
                        get: { store.launchesAtLogin },
                        set: { _ in store.toggleLoginItem() }
                    ))
                    if let error = store.loginItemError {
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(.red)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Hog Hunter opens with your Mac and samples in the background.\u{00A0} History only covers the time it has been running, so this is also what makes the Past Hour and Past 24 Hours views able to reach a full day.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }
}

// MARK: - Theme Tab

private struct ThemeSettingsTab: View {
    @EnvironmentObject private var store: HogStore

    @AppStorage(HogStore.Key.appearance) private var appearance = AppearanceChoice.light.rawValue

    var body: some View {
        Form {
            Section("Theme") {
                Picker("Theme", selection: $appearance) {
                    ForEach(AppearanceChoice.allCases) { Text($0.rawValue).tag($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                Text("Light is the default when no theme is stored.\u{00A0} System follows the Mac, and Light and Dark pin it either way, here and in the menu bar panel.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }
}

// MARK: - Alerts Tab

private struct AlertsSettingsTab: View {
    @EnvironmentObject private var store: HogStore

    @AppStorage(HogStore.Key.alertsEnabled) private var alertsEnabled = false
    @AppStorage(HogStore.Key.alertThresholdPercent) private var alertThreshold: Double = 300
    @AppStorage(HogStore.Key.alertSustainedMinutes) private var alertSustainedMinutes: Int = 5
    @AppStorage(HogStore.Key.alertWebhookURL) private var alertWebhookURL: String = ""

    var body: some View {
        Form {
            AlertsSection(
                alerts: store.alerts,
                enabled: $alertsEnabled,
                threshold: $alertThreshold,
                sustainedMinutes: $alertSustainedMinutes,
                webhookURL: $alertWebhookURL
            )
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }
}

// MARK: - Cleaner Tab

private struct CleanerSettingsTab: View {
    @EnvironmentObject private var store: HogStore
    @State private var exclusions: CleanerExclusions = CleanerExclusions.load()
    @State private var tempPolicy = TempFileSafetyPolicy.load()
    @State private var tempHoursDraft = Int(TempFileSafetyPolicy.defaultHours)

    private func applyTempHours() {
        guard TempFileSafetyPolicy.isValid(Double(tempHoursDraft)) else { return }
        tempPolicy = TempFileSafetyPolicy.save(hours: Double(tempHoursDraft))
    }

    var body: some View {
        Form {
            Section("Temp File Safety") {
                HStack {
                    Stepper(value: $tempHoursDraft, in: Int(TempFileSafetyPolicy.allowedHours.lowerBound)...Int(TempFileSafetyPolicy.allowedHours.upperBound)) {
                        HStack {
                            Text("Leave Files Newer Than")
                            TextField("Hours", value: $tempHoursDraft, format: .number.grouping(.never))
                                .frame(width: 60)
                                .onSubmit { applyTempHours() }
                            Text("Hours")
                        }
                    }
                    Button("Apply") { applyTempHours() }
                        .disabled(!TempFileSafetyPolicy.isValid(Double(tempHoursDraft))
                            || Double(tempHoursDraft) == tempPolicy.minimumUntouchedHours)
                }
                Text("Files changed in the last \(tempPolicy.hoursLabel) hours stay.\u{00A0} Choose 1 to 8,760 hours, then Apply or press Return.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Presets:")
                    ForEach([24, 72, 168, 720], id: \.self) { hours in
                        Button("\(hours) Hours") {
                            tempHoursDraft = hours
                            applyTempHours()
                        }
                        .controlSize(.small)
                    }
                }
                Text("This applies before temp files are offered, including ones that are not ticked.\u{00A0} Git projects and recognizable source folders stay protected at every age.\u{00A0} An idle file is not a backup.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("Category Exclusions") {
                Text("Excluded categories are skipped during disk scans and will never be cleaned.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(CleanCategory.allCases) { category in
                    Toggle(isOn: Binding(
                        get: { exclusions.isCategoryExcluded(category) },
                        set: { isExcluded in
                            // Edit the stored value, not this view's copy, so a
                            // change made from the iPhone in the meantime survives.
                            exclusions = CleanerExclusions.update { current in
                                if isExcluded {
                                    current.excludedCategories.insert(category.rawValue)
                                } else {
                                    current.excludedCategories.remove(category.rawValue)
                                }
                            }
                        }
                    )) {
                        HStack(spacing: 8) {
                            Image(systemName: category.icon)
                                .frame(width: 16)
                                .foregroundStyle(.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(category.title)
                                    .font(.system(size: 12, weight: .medium))
                                Text(category == .tempFiles ? tempPolicy.categoryDescription : category.description)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }

            Section("Custom Excluded Folders") {
                Text("Files in these directories or their subfolders are preserved and skipped.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if exclusions.excludedPaths.isEmpty {
                    Text("No custom excluded folders.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                } else {
                    ForEach(exclusions.excludedPaths, id: \.self) { path in
                        HStack {
                            Image(systemName: "folder")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                            Text(path)
                                .font(.system(size: 11, design: .monospaced))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            Button {
                                exclusions = CleanerExclusions.update { $0.removePath(path) }
                            } label: {
                                Image(systemName: "trash")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove exclusion")
                        }
                    }
                }

                Button("Add Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.prompt = "Exclude Folder"
                    if panel.runModal() == .OK, let url = panel.url {
                        let path = (url.path as NSString).standardizingPath
                        exclusions = CleanerExclusions.update { current in
                            if !current.excludedPaths.contains(path) { current.excludedPaths.append(path) }
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
        .onAppear {
            exclusions = CleanerExclusions.load()
            tempPolicy = TempFileSafetyPolicy.load()
            tempHoursDraft = Int(tempPolicy.minimumUntouchedHours)
        }
    }
}

// MARK: - Maintenance Tab

private struct AutomaticCleanupSettingsSection: View {
    @State private var regimen = CleanRegimen.load().sanitized()
    @State private var trashExcluded = CleanerExclusions.load().isCategoryExcluded(.trash)
    @State private var confirmRun = false
    @ObservedObject private var runner = CleanRegimenRunner.shared

    private func edit(_ change: (inout CleanRegimen) -> Void, resetSchedule: Bool = false) {
        var saved = CleanRegimen.load().sanitized()
        change(&saved)
        saved = saved.sanitized()
        saved.save()
        regimen = saved
        if resetSchedule && saved.isEnabled { runner.scheduleFromNow(regimen: saved) }
        else { runner.refreshSchedule(regimen: saved) }
    }

    private var managedInterval: Double? {
        InfisicalStore.shared.double(for: InfisicalKey.regimenIntervalHours)
    }

    private func hourLabel(_ hours: Double) -> String {
        hours == 1 ? "1 Hour" : "\(hours.formatted()) Hours"
    }

    var body: some View {
        Section("Automatic Cleanup & Trash") {
            Toggle("Automatic Cleanup", isOn: Binding(
                get: { regimen.isEnabled },
                set: { value in edit({ $0.isEnabled = value }, resetSchedule: true) }
            ))
            if regimen.isEnabled {
                if let interval = managedInterval {
                    LabeledContent("Cleanup Frequency", value: hourLabel(interval) + " · managed by Infisical")
                } else {
                    Picker("Cleanup Frequency", selection: Binding(
                        get: { regimen.intervalHours },
                        set: { value in edit({ $0.intervalHours = value }, resetSchedule: true) }
                    )) {
                        ForEach(Array(Set([1.0, 4, 12, 24, regimen.intervalHours])).sorted(), id: \.self) {
                            Text(hourLabel($0)).tag($0)
                        }
                    }
                }
                Picker("Wait for Mac to Be Idle", selection: Binding(
                    get: { regimen.requireIdleMinutes },
                    set: { value in edit { $0.requireIdleMinutes = value } }
                )) {
                    ForEach(Array(Set([0.0, 5, 15, 30, 60, regimen.requireIdleMinutes])).sorted(), id: \.self) {
                        Text($0 == 0 ? "No Minimum" : "\($0.formatted()) Minutes").tag($0)
                    }
                }
                Toggle("Skip During Builds", isOn: Binding(
                    get: { regimen.avoidDuringBuilds },
                    set: { value in edit { $0.avoidDuringBuilds = value } }
                ))
                Toggle("Only Run While a Hog Hunter Panel Is Open", isOn: Binding(
                    get: { regimen.requireUserPresent },
                    set: { value in edit { $0.requireUserPresent = value } }
                ))
                Toggle("Empty Trash When Space Is Low", isOn: Binding(
                    get: { regimen.emptyTrashBelowGB != nil },
                    set: { value in edit { $0.emptyTrashBelowGB = value ? 40 : nil } }
                ))
                if let threshold = regimen.emptyTrashBelowGB {
                    Picker("Empty Trash At or Below", selection: Binding(
                        get: { regimen.emptyTrashBelowGB ?? 40 },
                        set: { value in edit { $0.emptyTrashBelowGB = value } }
                    )) {
                        ForEach(Array(Set([15.0, 25, 40, 60, 80, threshold])).sorted(), id: \.self) {
                            Text("\($0.formatted()) GB Free").tag($0)
                        }
                    }
                    Text(trashExcluded
                         ? "Trash is excluded in Settings → Cleaner, so scheduled cleanup will skip it."
                         : "Only a scheduled cleanup can empty the Trash.\u{00A0} When its conditions are met, items are permanently deleted.\u{00A0} Run Now does not empty it.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Scheduled cleanup leaves the Trash alone.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Schedule Status", value: runner.statusLine)
                Button("Run Cleanup Now…") { confirmRun = true }
                    .disabled(runner.isRunning)
            } else {
                Text("This schedule will not delete files or empty the Trash.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear {
            regimen = CleanRegimen.load().sanitized()
            trashExcluded = CleanerExclusions.load().isCategoryExcluded(.trash)
        }
        .sheet(isPresented: $confirmRun) {
            RegimenRunConfirmationView {
                confirmRun = false
                runner.runNow()
            } cancel: { confirmRun = false }
        }
    }
}

private struct MaintenanceSettingsTab: View {
    @EnvironmentObject private var store: HogStore

    var body: some View {
        MaintenanceSettingsContent(maintain: store.maintain)
    }
}

private struct MaintenanceSettingsContent: View {
    @ObservedObject var maintain: MaintainStore

    var body: some View {
        Form {
            AutomaticCleanupSettingsSection()
            Section("Scheduled Maintenance Steps") {
                Text("Configure which tasks Hog Hunter runs during automated maintenance sweeps.\u{00A0} Steps turned off here will not run on future sweeps and will be hidden from the active Maintain panel.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                ForEach(maintain.visibleCatalog) { entry in
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(alignment: .top) {
                            Toggle(isOn: Binding(
                                get: { maintain.stepToggles[entry.id] ?? (!MaintainStore.defaultOffSteps.contains(entry.id)) },
                                set: { maintain.setStepEnabled(entry.id, enabled: $0) }
                            )) {
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 6) {
                                        Text(entry.title)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(entry.isInstalled ? Color.primary : Color.secondary)

                                        if !entry.isInstalled {
                                            if let tool = entry.associatedTool {
                                                Link(destination: URL(string: tool.installUrl)!) {
                                                    HStack(spacing: 3) {
                                                        Image(systemName: "arrow.up.right.square")
                                                            .font(.system(size: 10))
                                                        Text("Install \(tool.name)")
                                                            .font(.system(size: 11, weight: .medium))
                                                            .italic()
                                                    }
                                                    .foregroundStyle(.blue)
                                                }
                                                .help("Run in Terminal: \(tool.installCommand)")

                                                Text("• Not Installed")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(.orange)
                                                    .italic()
                                            }
                                        }
                                    }

                                    if !entry.description.isEmpty {
                                        Text(entry.description)
                                            .font(.system(size: 11))
                                            .foregroundStyle(.secondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                            }
                            .disabled(!entry.isInstalled)
                            .opacity(entry.isInstalled ? 1.0 : 0.65)
                        }

                        // If multiple installations of this tool exist, let the user select which one to connect
                        if let tool = entry.associatedTool, tool.hasMultipleInstallations,
                           ToolCatalog.engineRunsPickedPath(tool) {
                            HStack(spacing: 6) {
                                Text("Connected CLI:")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Picker("", selection: Binding(
                                    get: { maintain.toolPaths[tool.id] ?? tool.installedPaths.first ?? "" },
                                    set: { maintain.setToolPath(toolId: tool.id, path: $0) }
                                )) {
                                    ForEach(tool.installedPaths, id: \.self) { path in
                                        Text(path).tag(path)
                                    }
                                }
                                .pickerStyle(.menu)
                                .font(.system(size: 11))
                            }
                            .padding(.leading, 24)
                        }

                        // Recent 24h history for this task
                        stepHistoryView(for: entry.id)
                            .padding(.leading, 24)
                    }
                    .padding(.vertical, 4)
                }

                if let err = maintain.lastError {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Maintenance Sweeps & Thresholds") {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Cache Reclaim Disk Threshold:")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(Int(maintain.lowFreeGiB)) GB")
                            .font(.system(size: 12, weight: .bold))
                    }
                    Slider(value: $maintain.lowFreeGiB, in: CompanionMaintainLimits.lowFreeGiBRange, step: CompanionMaintainLimits.lowFreeGiBStep)
                        .onChange(of: maintain.lowFreeGiB) { _ in maintain.saveMaintainConfig() }
                    Text("Trigger cache reclaim when available disk space falls below this limit (default 80 GB).")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("PM2 Log Truncation Cap:")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(maintain.pm2LogsCapMB) MB")
                            .font(.system(size: 12, weight: .bold))
                    }
                    Slider(value: Binding(
                        get: { Double(maintain.pm2LogsCapMB) },
                        set: { maintain.pm2LogsCapMB = Int($0) }
                    ), in: Double(CompanionMaintainLimits.pm2LogsCapMBRange.lowerBound)...Double(CompanionMaintainLimits.pm2LogsCapMBRange.upperBound), step: Double(CompanionMaintainLimits.pm2LogsCapMBStep))
                        .onChange(of: maintain.pm2LogsCapMB) { _ in maintain.saveMaintainConfig() }
                    Text("Truncate Node.js PM2 process manager logs in ~/.pm2/logs that exceed this file size.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Merged Git Worktree Retention:")
                            .font(.system(size: 12, weight: .medium))
                        Spacer()
                        Text("\(maintain.worktreeRetireMinDays) days")
                            .font(.system(size: 12, weight: .bold))
                        Stepper("", value: Binding(
                            get: { maintain.worktreeRetireMinDays },
                            set: {
                                maintain.worktreeRetireMinDays = $0
                                maintain.saveWorktreeRetireMinDays()
                            }
                        ), in: CompanionMaintainLimits.worktreeRetireDaysRange)
                        .labelsHidden()
                        .help("Choose 1 to 90 whole days")
                    }
                    Text("Choose 1 to 90 whole days; default \(MaintainDefaults.worktreeRetireMinDays) days.\u{00A0} Only clean, merged, inactive worktrees are eligible.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Remote Server Maintenance Host:")
                        .font(.system(size: 12, weight: .medium))
                    HStack {
                        TextField("e.g. user@server.example.com or ssh-alias", text: $maintain.coolifySSHHost)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { maintain.setCoolifyHost(maintain.coolifySSHHost) }
                        Button("Save") {
                            maintain.setCoolifyHost(maintain.coolifySSHHost)
                        }
                        .disabled(maintain.coolifySSHHost.trimmingCharacters(in: .whitespacesAndNewlines) == maintain.coolifyHost.trimmingCharacters(in: .whitespacesAndNewlines))

                        if !maintain.coolifyHost.isEmpty {
                            Button("Clear") {
                                maintain.coolifySSHHost = ""
                                maintain.setCoolifyHost("")
                            }
                        }
                    }
                    Text("SSH destination for remote Docker and system maintenance sweeps.\u{00A0} Supports ~/.ssh/config aliases or user@host with key-based authentication.\u{00A0} Leave blank to disable.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Xcode DerivedData Path:")
                        .font(.system(size: 12, weight: .medium))
                    HStack {
                        TextField("Auto-detected or custom path", text: $maintain.customDerivedDataPath)
                            .textFieldStyle(.roundedBorder)
                            .onSubmit { maintain.saveMaintainConfig() }
                        Button("Save") {
                            maintain.saveMaintainConfig()
                        }
                        Button("Auto") {
                            maintain.customDerivedDataPath = ""
                            maintain.saveMaintainConfig()
                        }
                    }
                    Text("Auto-detects custom IDECustomDerivedDataLocation from Xcode (e.g. /Volumes/External/Excluded/Xcode/DerivedData).")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 2)
            }

            Section("Custom Maintenance Scripts & Plugins") {
                Text("Extend Hog Hunter with custom shell scripts, Python utilities, or observed system jobs.\u{00A0} Place executables in ~/.hoghunter/maintenance/scripts/ or register them in registry.json.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if maintain.customScripts.isEmpty {
                    Text("No custom scripts or plugins found.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(maintain.customScripts) { script in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(script.displayName)
                                        .font(.system(size: 12, weight: .medium))
                                    Text(script.mode.uppercased())
                                        .font(.system(size: 9, weight: .bold))
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(script.isOwned ? Color.blue.opacity(0.15) : Color.gray.opacity(0.15), in: Capsule())
                                        .foregroundStyle(script.isOwned ? .blue : .secondary)
                                    Text(script.scope.capitalized)
                                        .font(.system(size: 9, weight: .medium))
                                        .foregroundStyle(.secondary)
                                }
                                Text(script.path)
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if !script.owner.isEmpty {
                                    Text(script.owner)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                        }
                        .padding(.vertical, 2)
                    }
                }

                HStack {
                    Button("Open Scripts Folder") {
                        maintain.revealScriptsFolder()
                    }
                    Button("Open Registry JSON") {
                        maintain.openRegistryFile()
                    }
                }
                .padding(.top, 4)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }

    private func stepHistoryView(for stepId: String) -> some View {
        let history24h = maintain.history24h(for: stepId)
        return HStack(spacing: 8) {
            if let last = history24h.lastRunDate {
                Text("Last ran \(relativeDate(last))")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            } else {
                Text("Not run yet")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Text("•")
                .foregroundStyle(.secondary)
                .font(.system(size: 10))

            Text("\(history24h.runsCount) runs in 24h (\(history24h.successCount) done, \(history24h.failCount) failed)")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)

            if !history24h.recentOutcomes.isEmpty {
                HStack(spacing: 2) {
                    ForEach(history24h.recentOutcomes.suffix(10)) { sample in
                        Capsule()
                            .fill(statusColor(sample.status))
                            .frame(width: 4, height: 10)
                            .help("\(sample.status.capitalized): \(sample.reason)")
                    }
                }
            }
        }
    }

    private func statusColor(_ status: String) -> Color {
        switch status {
        case "ran": return .green
        case "failed": return .red
        default: return Color.secondary.opacity(0.3)
        }
    }

    private func relativeDate(_ date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .abbreviated
        return formatter.localizedString(for: date, relativeTo: Date())
    }
}

// MARK: - iPhone Tab

private struct IPhoneSettingsTab: View {
    @EnvironmentObject private var store: HogStore
    @State private var confirmRevokeAll = false

    static func deviceCaption(_ device: CompanionDevice) -> String {
        let paired = device.pairedAt.formatted(date: .abbreviated, time: .shortened)
        guard let seen = device.lastSeenAt else { return "Paired \(paired)" }
        let relative = RelativeDateTimeFormatter().localizedString(for: seen, relativeTo: Date())
        return "Paired \(paired), last seen \(relative)"
    }

    var body: some View {
        Form {
            Section("iPhone") {
                Toggle("Share With iPhone", isOn: $store.shareWithIPhone)
                Text("The Hog Hunter iPhone app can see this list on the same Wi-Fi or over Tailscale.\u{00A0} With the opt-ins below it can also act on this Mac: quit, tame or sample apps, run the cleaner, and change cleaner exclusions, the panel view, refresh, alerts and the webhook.\u{00A0} Each opt-in is off until you turn it on, and controls are accepted only from your local network or Tailscale.\u{00A0} Turn Share With iPhone off on a network you do not trust.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if store.shareWithIPhone {
                    LabeledContent("Pairing Code") {
                        PairingCodeField(
                            code: spacedCode(store.companionCode),
                            rawCode: store.companionCode
                        )
                    }
                    Text(store.companionStatus)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    HStack {
                        Button("Copy Code") { copyCompanionCode() }
                        Button("New Code") { store.regenerateCompanionCode() }
                    }
                    Text("The code pairs a new iPhone, which then keeps a token of its own.\u{00A0} A new code does not disconnect a phone that is already paired.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Paired iPhones") {
                if store.pairedDevices.isEmpty {
                    Text("No iPhone has paired yet.\u{00A0} A phone that pairs is listed here, and you can remove it at any time.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    ForEach(store.pairedDevices) { device in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device.name)
                                    .font(.system(size: 12, weight: .medium))
                                Text(Self.deviceCaption(device))
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Revoke") { store.revokeCompanionDevice(id: device.id) }
                                .help("Cut this iPhone off.\u{00A0} It must pair again to reconnect.")
                        }
                    }
                    if store.pairedDevices.count > 1 {
                        Button("Revoke All") { confirmRevokeAll = true }
                    }
                }
            }

            if store.shareWithIPhone {
                Section("Remote Control") {
                    Toggle("Allow iPhone to Quit or Tame Apps & Processes", isOn: $store.allowRemoteQuit)
                    Text("When enabled, the paired iPhone can quit, force quit, tame, or sample user-owned apps.\u{00A0} The phone asks you to confirm each one.\u{00A0} System-critical processes and other users' processes are always protected.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow iPhone to Run Disk Cleaner", isOn: $store.allowRemoteClean)
                    Text("When enabled, the paired iPhone can scan this Mac, choose which items to clean, and run a Standard or an Extreme clean (after you tick the Extreme notice on the phone).\u{00A0} A local snapshot is taken first and items go to the Trash.\u{00A0} Every clean that removes something is added to the cleanup history.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow iPhone to Change Exclusions & View", isOn: $store.allowRemoteEdit)
                    Text("When enabled, the paired iPhone can exclude cleaner categories and folders, switch this panel's timing, grouping, and CPU scale, and change the refresh interval, alerts, and webhook.\u{00A0} The webhook URL can be replaced or cleared from the phone but never read back.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow iPhone to Run Maintenance", isOn: $store.allowRemoteMaintain)
                    Text("When enabled, the paired iPhone can start a full Maintain run and read what each step did.\u{00A0} A run can retire old merged git worktrees, trim caches and build folders, and run maintenance on remote servers.\u{00A0} The phone asks you to confirm each run.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow iPhone to See Server Status", isOn: $store.allowRemoteServerStatus)
                    Text("When enabled, a paired iPhone on your local network or Tailscale can read what this Mac reads from your server: its CPU, memory, disks, databases, directories, tools, processes and workloads, and the server's flagged issues.\u{00A0} These name server internals, so they never go to the shared pairing code or to an address outside your network.\u{00A0} The phone cannot act on the server with this.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Toggle("Allow iPhone to Control the Server", isOn: $store.allowRemoteServerControl)
                        .disabled(!store.allowRemoteServerStatus)
                    Text("When enabled with server status above, a paired iPhone connected over Tailscale can quit, tame or sample server processes, stop or restart Coolify workloads, and scan or run server maintenance.\u{00A0} The phone confirms each action, this Mac checks the row against its own current reading, and the server rechecks it again.\u{00A0} It never works over the local network, because that link is not encrypted.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("A phone without the code can ask to pair.\u{00A0} This Mac then shows an alert where you can allow it and pick the first three choices.\u{00A0} Running maintenance, seeing server status and controlling the server are never offered there.\u{00A0} Turn them on here, on purpose.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Section("Remote Access (Tailscale)") {
                    let addresses = CompanionServer.detectHostAddresses()
                    LabeledContent("Port") {
                        Text("\(store.companionPort)")
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                    }
                    if let ts = addresses.tailscaleIP {
                        LabeledContent("Tailscale IP") {
                            Text(ts)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    if let loc = addresses.localIP {
                        LabeledContent("Local Wi-Fi IP") {
                            Text(loc)
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    Text("Away from this Wi-Fi, connect over Tailscale using your Tailscale IP or MagicDNS name.\u{00A0} Do not forward port \(store.companionPort) from your router.\u{00A0} The connection is not encrypted, so quit, tame, clean, and edit commands are accepted only from your local network or Tailscale.")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
        .onAppear { store.refreshPairedDevices() }
        .alert("Revoke All iPhones?", isPresented: $confirmRevokeAll) {
            Button("Revoke All", role: .destructive) { store.revokeAllCompanionDevices() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Every paired iPhone is cut off and must pair again.")
        }
    }

    private func spacedCode(_ code: String) -> String {
        guard code.count > 4 else { return code }
        let split = code.index(code.startIndex, offsetBy: 4)
        return "\(code[..<split]) \(code[split...])"
    }

    private func copyCompanionCode() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(store.companionCode, forType: .string)
    }
}

private struct PairingCodeField: View {
    let code: String
    let rawCode: String
    @State private var isHovering = false
    @State private var justCopied = false
    /// Pending "Copied" reset, cancelled on a re-click so only the newest click
    /// controls the badge.
    @State private var copyResetTask: Task<Void, Never>?
    @State private var cursorPushed = false

    var body: some View {
        Button(action: copyToClipboard) {
            HStack(spacing: 8) {
                Text(code)
                    .font(.system(.title3, design: .monospaced))
                    .foregroundStyle(.primary)

                if justCopied {
                    HStack(spacing: 3) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 10, weight: .bold))
                        Text("Copied")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(.green)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.green.opacity(0.12), in: Capsule())
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
                } else if isHovering {
                    HStack(spacing: 3) {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 10))
                        Text("Click to copy")
                            .font(.system(size: 11))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.06), in: Capsule())
                    .transition(.opacity)
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isHovering || justCopied ? Color.primary.opacity(0.05) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
            if hovering {
                if !cursorPushed {
                    NSCursor.pointingHand.push()
                    cursorPushed = true
                }
            } else {
                if cursorPushed {
                    NSCursor.pop()
                    cursorPushed = false
                }
            }
        }
        .onDisappear {
            if cursorPushed {
                NSCursor.pop()
                cursorPushed = false
            }
        }
        .help(justCopied ? "Copied" : "Click to copy")
        .accessibilityLabel("Pairing Code \(code)")
        .accessibilityHint(justCopied ? "Copied to clipboard" : "Click to copy pairing code to clipboard")
    }

    private func copyToClipboard() {
        //  A second click inside the window must own the whole window: cancel the
        //  pending reset first, or the first click's timer clears "Copied" early.
        copyResetTask?.cancel()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(rawCode, forType: .string)
        withAnimation(.easeInOut(duration: 0.15)) {
            justCopied = true
        }
        copyResetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) {
                justCopied = false
            }
        }
    }
}

// MARK: - About Tab

private struct AboutSettingsTab: View {
    // Sparkle self-update state.  Observing keeps "Automatic Updates" and the
    // check button in step with the updater without touching HogStore.
    @ObservedObject private var updater = AppUpdater.shared

    var body: some View {
        Form {
            Section("About") {
                HStack(spacing: 14) {
                    Image(nsImage: NSApp.applicationIconImage)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 56, height: 56)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Hog Hunter")
                            .font(.headline)
                        Text(SettingsView.versionString)
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.vertical, 4)

                // Storage, Network and Maintenance are pages of the Dashboard
                // window (its sidebar), not windows of their own; the menu bar
                // drop-down has no tabs.
                Button("Open Activity Monitor") { HogActions.openActivityMonitor() }
                    .buttonStyle(.link)
                Text("Storage, Network and Maintenance are pages in the Dashboard window.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            // Sparkle 2 self-update (see docs/AUTO-UPDATE.md).  A build whose
            // Info.plist carries the update feed and signing key checks
            // hourly and installs while the app is idle; anything else says
            // Off and explains why.
            Section("Software Update") {
                HStack {
                    Text("Automatic Updates")
                    Spacer(minLength: 0)
                    Text(updater.availability.summary)
                        .foregroundStyle(.secondary)
                }
                Button("Check for Updates…") { updater.checkForUpdates() }
                    .disabled(!updater.canCheckForUpdates)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
    }
}

// MARK: - Alerts

/// Its own view so it can observe `Alerts` directly and redraw when the
/// authorization answer comes back.
private struct AlertsSection: View {
    @ObservedObject var alerts: Alerts
    @Binding var enabled: Bool
    @Binding var threshold: Double
    @Binding var sustainedMinutes: Int
    @Binding var webhookURL: String

    var body: some View {
        Section("Alerts") {
            Toggle("Notify Me About Sustained Hogs", isOn: $enabled)

            VStack(alignment: .leading, spacing: 4) {
                Slider(value: $threshold, in: 100...1000, step: 50) {
                    Text("CPU Above")
                } minimumValueLabel: {
                    Text("100%")
                } maximumValueLabel: {
                    Text("1000%")
                }
                Text(thresholdExplanation)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            .disabled(!enabled)

            Stepper(value: $sustainedMinutes, in: 1...30) {
                Text("For \(sustainedMinutes) \(sustainedMinutes == 1 ? "Minute" : "Minutes")")
            }
            .disabled(!enabled)

            if enabled, alerts.authorizationDenied {
                Text("Notifications are off for Hog Hunter in System Settings.")
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }

        Section("Webhooks & Pushover") {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Webhook URL (Slack, Discord, Pushover, generic)", text: $webhookURL)
                    .textFieldStyle(.roundedBorder)
                Text("Sends a JSON alert payload when a sustained hog triggers.\u{00A0} Compatible with Slack, Discord, Pushover, and custom HTTP endpoints.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button("Send Test Webhook") {
                        alerts.sendTestWebhook(to: webhookURL)
                    }
                    .disabled(webhookURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if let status = alerts.lastWebhookStatus {
                        Text(status)
                            .font(.system(size: 11))
                            .foregroundStyle(status.hasPrefix("Delivered") ? Color.secondary : Color.red)
                            .lineLimit(1)
                    }
                }
                .padding(.top, 2)
            }
        }
    }

    /// The threshold is always stated on the per-core scale, whatever the rows
    /// are showing, because that is the number the alert compares against.
    private var thresholdExplanation: String {
        let cores = threshold / 100
        let coreText = cores == cores.rounded()
            ? String(format: "%.0f", cores)
            : String(format: "%.1f", cores)
        let plural = cores == 1 ? "core" : "cores"
        return "\(HogFormat.cpu(threshold)) of one core — about \(coreText) \(plural) fully busy."
    }
}

// MARK: - Window activation

// MARK: - Advanced Tab

/// The admin surface for the Infisical source of truth.  Hog Hunter is a
/// single-user local app, so the local user IS the admin and this gate is
/// that fact made visible, not a parallel auth system.  See INFISICAL.md.
private struct AdvancedSettingsTab: View {
    @EnvironmentObject private var store: HogStore
    @ObservedObject private var infisical = InfisicalSettings.shared

    @State private var authMode: InfisicalAuthMode = .machineIdentity
    @State private var secretPath = "/"
    @State private var serviceTokens: [InfisicalServiceToken] = []
    @State private var loadedEditor = false
    @State private var clientId = ""
    @State private var clientSecret = ""
    @State private var projectId = InfisicalSettings.shared.projectId
    @State private var notice: String?
    @State private var isWorking = false

    var body: some View {
        Form {
            Section("Infisical Settings Sync") {
                Text("Infisical sync is optional.\u{00A0} Without a connection, local settings and built-in defaults apply.\u{00A0} Credentials stay in this Mac's Keychain and are never shared with the iPhone.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Text("Status")
                    Spacer()
                    Text(infisical.isConfigured ? "Configured" : "Not configured")
                        .foregroundStyle(infisical.isConfigured ? .green : .secondary)
                }
                if let last = infisical.lastRefresh {
                    HStack {
                        Text("Last Sync")
                        Spacer()
                        Text(last, style: .relative)
                            .foregroundStyle(.secondary)
                    }
                }
                if let error = infisical.lastError {
                    Text(error)
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let notice {
                    Text(notice)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("Credential") {
                Picker("Authentication", selection: $authMode) {
                    ForEach(InfisicalAuthMode.allCases) { mode in Text(mode.title).tag(mode) }
                }
                .disabled(isWorking || infisical.isSaving)
                TextField("Active Project ID", text: $projectId)
                    .disabled(isWorking || infisical.isSaving)
                TextField(authMode == .machineIdentity ? "Settings Folder" : "New Settings Write Folder", text: $secretPath)
                    .disabled(isWorking || infisical.isSaving)
                if authMode == .machineIdentity {
                    TextField("Client ID", text: $clientId)
                    SecureField("Client Secret", text: $clientSecret)
                } else {
                    Text("Add a token for each exact prod folder and permission.\u{00A0} Only tokens for the active project are read.\u{00A0} Each token must have one exact folder scope; overlapping settings keys are refused.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                    ForEach($serviceTokens) { $entry in
                        VStack(alignment: .leading) {
                            TextField("Label", text: $entry.label)
                            TextField("Token Project ID", text: $entry.projectId)
                            TextField("Token Folder", text: $entry.secretPath)
                            SecureField("Service Token", text: $entry.token)
                            // Compact label+switch pairs, each switch immediately beside its
                            // own label.  The Toggle keeps its title for VoiceOver but renders
                            // only the switch (labelsHidden: a labeled Toggle in a grouped Form
                            // takes the full row as its ideal width - spreading the switch away
                            // from its label, or overflowing the window under fixedSize).  The
                            // Text is the visible label, hidden from VoiceOver to avoid a double
                            // read, and taps through to the same binding so the tap target spans
                            // label + switch.
                            HStack(spacing: 16) {
                                HStack(spacing: 6) {
                                    Text("Read Settings")
                                        .accessibilityHidden(true)
                                        .onTapGesture { $entry.reads.wrappedValue.toggle() }
                                    Toggle("Read Settings", isOn: $entry.reads)
                                        .labelsHidden()
                                }
                                .contentShape(Rectangle())
                                HStack(spacing: 6) {
                                    Text("Write Settings")
                                        .accessibilityHidden(true)
                                        .onTapGesture { $entry.writes.wrappedValue.toggle() }
                                    Toggle("Write Settings", isOn: $entry.writes)
                                        .labelsHidden()
                                }
                                .contentShape(Rectangle())
                                Spacer(minLength: 8)
                                Button("Remove") { serviceTokens.removeAll { $0.id == entry.id } }
                            }
                        }
                    }
                    Button("Add Service Token") {
                        serviceTokens.append(InfisicalServiceToken(projectId: projectId))
                    }
                }
                if infisical.hasCredentialDraft {
                    Text("Inherited credentials are a draft.\u{00A0} No connection runs until you confirm the identity and save, or choose service tokens.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                Text(InfisicalSettings.credentialNotice)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                HStack {
                    Button("Save Credential") { saveCredential() }
                        .disabled(!candidate.isComplete || isWorking || infisical.isSaving)
                    Button("Clear") { clearCredential() }
                        .disabled((!infisical.isConfigured && !infisical.hasCredentialDraft) || isWorking)
                    Spacer()
                    Button("Sync Now") { syncNow() }
                        .disabled(!infisical.isConfigured || infisical.isRefreshing || infisical.isSaving || isWorking)
                }
            }

            Section("Seed") {
                Text("Seeds the settings Infisical is missing, with this Mac's value where it keeps one and the shipped default otherwise.\u{00A0} Nothing Infisical already holds changes.\u{00A0} Secrets are never pushed from here; fill those in the Infisical dashboard.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Push Current Values to Infisical") { pushCurrent() }
                    .disabled(!infisical.isConfigured || isWorking)
            }
        }
        .formStyle(.grouped)
        .frame(width: SettingsView.windowWidth - 80)
        .onAppear {
            guard !loadedEditor, ApplicationRunMode.current.allowsLiveProbes else { return }
            loadedEditor = true
            if let saved = infisical.editingCredential {
                authMode = saved.effectiveMode
                clientId = saved.clientId
                clientSecret = saved.clientSecret
                projectId = saved.effectiveProjectId
                secretPath = saved.effectivePath
                serviceTokens = saved.serviceTokens ?? []
            }
        }
        .onChange(of: infisical.projectId) { previous, current in
            // Bootstrap may finish after this tab first appears.  Update only
            // an untouched field; never replace a project the admin is typing.
            if projectId == previous { projectId = current }
        }
    }

    private var candidate: InfisicalCredential {
        InfisicalCredential(clientId: authMode == .machineIdentity ? clientId : "",
            clientSecret: authMode == .machineIdentity ? clientSecret : "",
            projectId: projectId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
            mode: authMode, secretPath: secretPath, serviceTokens: authMode == .serviceTokens ? serviceTokens : nil)
    }

    private func saveCredential() {
        notice = nil
        isWorking = true
        Task { @MainActor in
            defer { isWorking = false }
            do {
                try await infisical.saveConfiguration(candidate)
                notice = "Connection verified and saved to Keychain."
            } catch {
                notice = "Save failed: \(InfisicalSettings.safeMessage(for: error))"
            }
        }
    }

    private func clearCredential() {
        do {
            try infisical.clearCredential()
        } catch {
            notice = "Clear failed: \(InfisicalSettings.safeMessage(for: error))"
            return
        }
        projectId = infisical.projectId
        clientId = ""
        clientSecret = ""
        serviceTokens = []
        secretPath = "/"
        notice = "Credential removed.\u{00A0} Local defaults stand until a credential is saved again."
    }

    private func syncNow() {
        Task { @MainActor in
            await infisical.refresh()
        }
    }

    private func pushCurrent() {
        notice = nil
        isWorking = true
        let expectedGeneration = infisical.connectionGeneration
        Task { @MainActor in
            defer { isWorking = false }
            do {
                // A seed that never overwrites (HH-271, HH-272):  see `InfisicalSeed`.
                // alertWebhookURL is a secret and is never pushed from here.
                notice = try await store.pushToInfisical(expectedGeneration: expectedGeneration).summary
            } catch {
                notice = InfisicalSeed.failureMessage(for: error)
            }
        }
    }
}
