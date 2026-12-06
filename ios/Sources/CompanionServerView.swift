import SwiftUI

private enum ServerFormat {
    static let dash = CompanionServerStatus.dash

    private static let relative: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return formatter
    }()

    static func age(_ date: Date?) -> String {
        guard let date else { return "an unknown time ago" }
        return relative.localizedString(for: date, relativeTo: Date())
    }

    static func color(_ severity: String?) -> Color {
        CompanionColor.color(severity ?? "calm")
    }

    static func diskDetail(_ device: CompanionServerDevice) -> String? {
        let free = device.freeText.map { "\($0) free" }
        let total = device.totalText.map { "\($0) total" }
        let parts = [free, total].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

// MARK: - Flagged Issues

/// Flagged Issues or All Systems Calm, covering the Mac and, when the phone
/// may see it, the server.  Says All Systems Calm only when that is true of
/// both: an empty list on a link that withholds the server's issues is the
/// Mac's calm alone.
struct FlaggedIssuesSection: View {
    enum Scope {
        case all, mac, server
    }

    let snapshot: CompanionSnapshot
    var scope: Scope = .all
    let macReadingIsCurrent: (Date) -> Bool
    /// Whether this phone may offer an action now: its opt-in is on and this
    /// link is one the Mac takes controls on.  Off unless the caller says so.
    var canAct: (CompanionIssueAction) -> Bool = { _ in false }
    var onAction: (CompanionFlaggedIssue, CompanionIssueAction) -> Void = { _, _ in }

    var body: some View {
        switch scope {
        case .all:
            allHosts
        case .mac:
            hostIssues(.mac)
        case .server:
            hostIssues(.server)
        }
    }

    @ViewBuilder
    private func hostIssues(_ host: Scope) -> some View {
        if let issues = snapshot.flaggedIssues,
           host == .mac || snapshot.flaggedIssuesCoverServer == true {
            let rows = issues.filter { $0.isServer == (host == .server) }
            if !rows.isEmpty || host == .mac || snapshot.server?.resolvedState() == .ok {
                Section {
                    if rows.isEmpty {
                        currentStatusRow(title: host == .mac ? "Mac Is Calm" : "Server Is Calm",
                                         note: nil, requiresCurrentServer: host == .server)
                    } else {
                        issueRows(rows)
                    }
                } header: {
                    issueHeading(count: rows.count)
                }
            }
        }
    }

    private func issueRows(_ issues: [CompanionFlaggedIssue]) -> some View {
        ForEach(issues) { issue in
            FlaggedIssueRow(
                issue: issue,
                action: issue.actionKind.flatMap { canAct($0) ? $0 : nil },
                onAction: { onAction(issue, $0) }
            )
        }
    }

    @ViewBuilder
    private var allHosts: some View {
        let summary = snapshot.flaggedSummary()
        if summary != .unavailable {
            Section {
                switch summary {
                case .unavailable:
                    EmptyView()
                case .issues(_, let serverIncluded):
                    issueRows(snapshot.flaggedIssues ?? [])
                    if !serverIncluded {
                        Text(Self.macOnlyNote)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                case .allCalm:
                    currentStatusRow(title: "All Systems Calm", note: nil, requiresCurrentServer: true)
                case .macCalmServerNotShown:
                    currentStatusRow(title: "Mac Is Calm", note: Self.macOnlyNote)
                case .macCalmServerUnknown:
                    currentStatusRow(title: "Mac Is Calm", note: Self.serverUnavailableNote)
                }
            } header: {
                if case .issues(let count, _) = summary {
                    issueHeading(count: count)
                } else {
                    issueHeading(count: 0)
                }
            }
        }
    }

    private static let macOnlyNote = "These cover this Mac.\u{00A0} See the Server tab for how to include the server."
    private static let serverUnavailableNote = "The server has no current reading."

    private func issueHeading(count: Int) -> some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            if count > 0 {
                let title = macReadingIsCurrent(context.date) ? "Flagged Issues" : "Last Known Issues"
                Text("\(title) (\(count))")
            } else {
                Text("Flagged Issues")
            }
        }
    }

    private func currentStatusRow(title: String, note: String?, requiresCurrentServer: Bool = false) -> some View {
        TimelineView(.periodic(from: Date(), by: 1)) { context in
            if !macReadingIsCurrent(context.date) {
                Label("Waiting for a Current Mac Reading", systemImage: "clock")
                    .foregroundStyle(.secondary)
            } else if requiresCurrentServer, !serverStatusCanSupportCalm(at: context.date) {
                if scope == .server {
                    Label("Waiting for a Current Server Reading", systemImage: "clock")
                        .foregroundStyle(.secondary)
                } else {
                    calmRow(title: "Mac Is Calm", note: Self.serverUnavailableNote)
                }
            } else {
                calmRow(title: title, note: note)
            }
        }
    }

    private func serverStatusCanSupportCalm(at date: Date) -> Bool {
        let status = snapshot.server?.resolvedState(now: date)
        return status == .ok || (scope == .all && status == .notConfigured)
    }

    private func calmRow(title: String, note: String?) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.shield.fill")
                .foregroundStyle(.green)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.subheadline.weight(.medium))
                if let note {
                    Text(note)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct FlaggedIssueRow: View {
    let issue: CompanionFlaggedIssue
    /// The button to show, already checked against the opt-ins and the link.
    let action: CompanionIssueAction?
    let onAction: (CompanionIssueAction) -> Void

    private var tint: Color {
        switch issue.priority {
        case 0: return .red
        case 1: return .orange
        case 2: return .yellow
        case 3: return .blue
        default: return .secondary
        }
    }

    private var icon: String {
        switch issue.priority {
        case 0: return "exclamationmark.octagon.fill"
        case 1: return "exclamationmark.triangle.fill"
        case 2: return "exclamationmark.circle.fill"
        case 3: return "info.circle.fill"
        default: return "checkmark.circle.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(issue.title)
                    .font(.subheadline.weight(.medium))
                Text(issue.message)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Label("\(issue.host) · \(issue.priorityText)", systemImage: issue.isServer ? "server.rack" : "laptopcomputer")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            if let action {
                Spacer(minLength: 4)
                // Bordered, so only the button takes the tap, not the whole row.
                Button(action.title) { onAction(action) }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("\(action.title): \(issue.title)")
            }
        }
    }
}

// MARK: - Server Tab

/// The selector stays visible while the Server tab's readings scroll.
struct ServerSectionPicker: View {
    let snapshot: CompanionSnapshot
    @Binding var selection: CompanionServerSection
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let frame = ServerScreenshotFrame.current
        if case .available(let server) = snapshot.serverAccess,
           server.hasReading, frame == .top || frame == .section {
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    picker.pickerStyle(.menu)
                } else {
                    picker.pickerStyle(.segmented)
                }
            }
            .disabled(CompanionServerSection.screenshotSection != nil)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Color(uiColor: .systemGroupedBackground))
        }
    }

    private var picker: some View {
        Picker("Server Section", selection: $selection) {
            ForEach(CompanionServerSection.allCases) { choice in
                Text(choice.rawValue).tag(choice)
            }
        }
    }
}

/// The Server tab shows the Mac's last server reading alongside its existing controls.
struct ServerTabContent: View {
    let snapshot: CompanionSnapshot
    @Bindable var model: CompanionModel
    let section: CompanionServerSection
    /// The screenshot lane's flag.  The rows are far down a lazy list, so the
    /// frame's confirmation hangs off the top card instead.
    @State private var previewProcess: PendingServerProcessAction?
    /// The same ranking preference the process sections render with, so
    /// the preview confirmation targets a row from the list on screen.
    @AppStorage(ServerProcessRankingPicker.storageKey) private var processRanking = CompanionServerProcess.Ranking.cpu

    static let optInNote = "Server status on iPhone is off.\u{00A0} Turn on Allow iPhone to See Server Status in Hog Hunter Settings > iPhone on your Mac."
    static let linkNote = "Server status is on, but it reaches only a phone paired with its own token on your local network or Tailscale.\u{00A0} Connect that way, or pair this phone again, to see it."
    static let tooOldNote = "This Mac's copy of Hog Hunter is older than this app and does not share server status.\u{00A0} Update it on the Mac."
    static let notConfiguredNote = "This Mac has no server set up.\u{00A0} Set an SSH host in Hog Hunter Settings > Maintenance on your Mac."
    static let noReadingNote = "The Mac has not read the server yet.\u{00A0} This updates on its own."

    var body: some View {
        switch snapshot.serverAccess {
        case .macTooOld:
            machinesSection(server: nil)
            noteSection(icon: "arrow.up.circle", title: "Update the Mac", note: Self.tooOldNote)
        case .optInOff:
            machinesSection(server: nil)
            noteSection(icon: "lock", title: "Server Status Is Off", note: Self.optInNote)
        case .notOnThisLink:
            machinesSection(server: nil)
            noteSection(icon: "network.slash", title: "Not Available on This Connection", note: Self.linkNote)
        case .available(let server):
            let frame = ServerScreenshotFrame.current
            if frame == .top {
                machinesSection(server: server)
                stateSection(server)
                if server.resolvedState() != .notConfigured {
                    refreshSection
                }
            }
            if server.hasReading {
                ServerControlNote(snapshot: snapshot, model: model)
                if CompanionServerSection.screenshotShowsCleaner, server.host != nil {
                    ServerCleanerControls(snapshot: snapshot, model: model, showsTitle: true)
                    ServerCleanupSchedule(server: server)
                } else {
                    if server.host != nil {
                        switch section {
                        case .maintenance:
                            maintenanceSections(server)
                        case .storage:
                            serverCleanerLink
                        case .overview, .activity:
                            EmptyView()
                        }
                    }
                    ServerReadings(server: server, section: section, controls: ServerRowControls(snapshot: snapshot, model: model))
                    if frame == .top, server.host != nil, section.showsMaintenanceControls, section != .maintenance {
                        maintenanceSections(server)
                    }
                }
            } else if frame == .section {
                // A section capture before the Mac has read the server still says why it is empty.
                noteSection(icon: "hourglass", title: "No Reading Yet", note: Self.noReadingNote)
            }
        }
    }

    @ViewBuilder
    private func maintenanceSections(_ server: CompanionServerStatus) -> some View {
        serverCleanerLink
        IncludeInMacMaintenanceSection(snapshot: snapshot, model: model)
        ServerCleanupSchedule(server: server)
    }

    private var serverCleanerLink: some View {
        Section {
            NavigationLink("Server Disk Cleaner") {
                ServerDiskCleanerView(snapshot: snapshot, model: model)
            }
        }
    }

    /// The two machines side by side.  A phone that cannot read the server
    /// still shows the card, with dashes, so the layout does not imply there is
    /// only one machine.
    private func machinesSection(server: CompanionServerStatus?) -> some View {
        Section {
            HStack(alignment: .top, spacing: 12) {
                MachineCard(
                    icon: "laptopcomputer",
                    kind: "Mac",
                    name: snapshot.hostName,
                    cpu: snapshot.hasBaseline ? snapshot.pulse.cpuText : nil,
                    cpuSeverity: snapshot.pulse.cpuSeverity,
                    memory: String(format: "%.0f%%", snapshot.pulse.memoryPercent),
                    memorySeverity: snapshot.pulse.pressureSeverity,
                    disk: snapshot.storage.map { String(format: "%.0f%% used", $0.usedPercent) },
                    diskSeverity: nil
                )
                MachineCard(
                    icon: "server.rack",
                    kind: "Server",
                    name: server?.host ?? ServerFormat.dash,
                    cpu: server?.headline?.cpuText,
                    cpuSeverity: server?.headline?.cpuSeverity,
                    memory: server?.headline?.memoryText,
                    memorySeverity: server?.headline?.memorySeverity,
                    disk: server?.headline?.diskText,
                    diskSeverity: server?.headline?.diskSeverity
                )
            }
            .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
            .modifier(ServerProcessConfirmation(pending: $previewProcess, host: server?.host, model: model))
            .onAppear {
                guard ProcessInfo.processInfo.arguments.contains("-HogHunterServerConfirm"), previewProcess == nil,
                      let row = server?.processes(for: processRanking)?.first else { return }
                previewProcess = PendingServerProcessAction(row: row, action: "quit")
            }
        } header: {
            Text("Mac and Server")
        }
    }

    /// The Mac card's Refresh button.  No confirmation: it reads the server
    /// again and changes nothing there.  Pull to refresh does the same.
    private var refreshSection: some View {
        Section {
            TimelineView(.periodic(from: Date(), by: 1)) { context in
                Button {
                    Task { await model.refreshServer() }
                } label: {
                    HStack {
                        Label("Refresh Server Reading", systemImage: "arrow.clockwise")
                        Spacer()
                        if model.isRefreshingServer {
                            ProgressView()
                        }
                    }
                }
                .disabled(model.isRefreshingServer || !model.controlsReachable || model.serverRefreshRetryRemaining(now: context.date) > 0)
                if let countdown = CompanionFreshness.countdownText(remainingSeconds: model.serverRefreshRetryRemaining(now: context.date)) {
                    Label(countdown, systemImage: "clock")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            if let note = model.serverRefreshNote {
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } footer: {
            Text("Asks the Mac to read the server now instead of at its next minute.\u{00A0} Nothing on the server changes.")
        }
    }

    private func noteSection(icon: String, title: String, note: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon)
                    .font(.subheadline.weight(.semibold))
                Text(note)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder
    private func stateSection(_ server: CompanionServerStatus) -> some View {
        switch server.resolvedState() {
        case .ok:
            Section {
                LabeledContent("Last Reading", value: ServerFormat.age(server.generatedAt))
            }
        case .notConfigured:
            noteSection(icon: "server.rack", title: "No Server Set Up", note: Self.notConfiguredNote)
        case .noReading:
            noteSection(icon: "hourglass", title: "No Reading Yet", note: Self.noReadingNote)
        case .stale:
            noteSection(
                icon: "clock.badge.exclamationmark",
                title: "Stale Reading",
                note: "The server's last reading is from \(ServerFormat.age(server.generatedAt)).\u{00A0} The numbers below may be out of date."
            )
        case .error:
            noteSection(
                icon: "exclamationmark.triangle.fill",
                title: "Could Not Read the Server",
                note: errorNote(server)
            )
        }
    }

    private func errorNote(_ server: CompanionServerStatus) -> String {
        let reason = server.errorText ?? "The Mac could not reach the server."
        guard server.hasReading else { return reason }
        return "\(reason)\u{00A0} The numbers below are from \(ServerFormat.age(server.generatedAt))."
    }
}

private struct MachineCard: View {
    let icon: String
    let kind: String
    let name: String
    let cpu: String?
    let cpuSeverity: String?
    let memory: String?
    let memorySeverity: String?
    let disk: String?
    let diskSeverity: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(kind, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(name)
                .font(.subheadline.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            reading("CPU", cpu, cpuSeverity)
            reading("Memory", memory, memorySeverity)
            reading("Disk", disk, diskSeverity)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func reading(_ label: String, _ value: String?, _ severity: String?) -> some View {
        HStack(spacing: 4) {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer(minLength: 4)
            Text(value ?? ServerFormat.dash)
                .monospacedDigit()
                .foregroundStyle(.primary)
        }
        .font(.caption)
    }
}

/// The screenshot lane's flags.  A UI capture sees only the top of a long list,
/// so a flag starts the list further down and every row gets looked at.
private enum ServerScreenshotFrame {
    /// `section` is a capture of one picker section: the cards above it are
    /// left off so the section's own rows sit on screen under the picker.
    case top, details, controls, section

    static var current: ServerScreenshotFrame {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("-HogHunterServerControls") { return .controls }
        if arguments.contains("-HogHunterServerDetails") { return .details }
        if arguments.contains("-HogHunterServerActivity") || arguments.contains("-HogHunterServerStorage") || arguments.contains("-HogHunterServerMaintenance") || arguments.contains("-HogHunterServerScan") { return .section }
        return .top
    }
}

/// Everything the block carries, in the order the Mac's card shows it.
private struct ServerReadings: View {
    let server: CompanionServerStatus
    let section: CompanionServerSection
    let controls: ServerRowControls
    @AppStorage(ServerProcessRankingPicker.storageKey) private var processRanking = CompanionServerProcess.Ranking.cpu

    var body: some View {
        // The details and controls frames start the Overview further down;
        // every other section shows its whole part.
        let frame = section == .overview ? ServerScreenshotFrame.current : .top
        if section.showsActivityReadings, frame == .top {
            activitySection
            pressureSection
        }
        if section.showsStorageReadings, frame != .controls {
            devicesSection
            sizeSection("App Databases", rows: server.databases)
            sizeSection("Directories", rows: server.directories)
            diagnosticsSection
        }
        if section.showsTools, frame != .controls {
            toolsSection
        }
        if frame != .details {
            if section.showsProcesses { processesSection }
            if section.showsWorkloads { workloadsSection }
        }
    }

    private var activitySection: some View {
        Section("Server Activity") {
            VStack(alignment: .leading, spacing: 6) {
                MeterRow(
                    title: "CPU",
                    value: server.cpu?.percentText,
                    percent: server.cpu?.percent,
                    severity: server.cpu?.severity,
                    detail: cpuDetail
                )
                if let history = server.cpu?.history, history.count >= 2 {
                    CpuSparklineView(samples: history, width: nil, height: 24)
                        .accessibilityLabel("Recent Server CPU")
                        .accessibilityValue("Latest \(Int(history.last ?? 0)) percent")
                }
            }
            MeterRow(title: "RAM", value: server.memory?.percentText, percent: server.memory?.percent, severity: server.memory?.severity, detail: server.memory?.detail)
            MeterRow(title: "Swap", value: server.swap?.percentText, percent: server.swap?.percent, severity: server.swap?.severity, detail: server.swap?.detail)
        }
    }

    private var cpuDetail: String {
        let cores = server.cpu?.cores.map { "\($0) cores" } ?? "\(ServerFormat.dash) cores"
        return "\(cores) · 1m load \(server.cpu?.loadText ?? ServerFormat.dash)"
    }

    @ViewBuilder
    private var pressureSection: some View {
        if let pressure = server.pressure {
            Section(pressure.isFresh() ? "Paging Activity" : "Paging Activity · Earlier Reading") {
                LabeledContent("Swap In", value: pressure.swapInText ?? ServerFormat.dash)
                LabeledContent("Swap Out", value: pressure.swapOutText ?? ServerFormat.dash)
                LabeledContent("Memory Stalls", value: pressure.memoryStallsText ?? ServerFormat.dash)
                if let sampledAt = pressure.sampledAt {
                    Text("Measured \(ServerFormat.age(sampledAt)).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var devicesSection: some View {
        if let devices = server.devices, !devices.isEmpty {
            Section("Server Disks") {
                ForEach(devices) { device in
                    VStack(alignment: .leading, spacing: 4) {
                        MeterRow(
                            title: device.title,
                            value: device.usedText,
                            percent: device.usedPercent,
                            severity: device.severity,
                            detail: ServerFormat.diskDetail(device)
                        )
                        // The Mac shows this in the disk's tooltip.
                        if let note = device.note, !note.isEmpty {
                            Text(note)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sizeSection(_ title: String, rows: [CompanionServerSizeRow]?) -> some View {
        if let rows, !rows.isEmpty {
            Section {
                ForEach(rows) { row in
                    HStack {
                        Text(row.name)
                            .font(.subheadline)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(row.bytesText ?? ServerFormat.dash)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Text(row.changeText ?? ServerFormat.dash)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(changeColor(row.changePercent))
                            .frame(minWidth: 48, alignment: .trailing)
                    }
                    .accessibilityElement(children: .combine)
                }
            } header: {
                Text(title)
            } footer: {
                Text("The right column is the change over the last day.")
            }
        }
    }

    private func changeColor(_ percent: Double?) -> Color {
        guard let percent, abs(percent) >= 0.1 else { return .secondary }
        return percent > 0 ? .red : .green
    }

    @ViewBuilder
    private var diagnosticsSection: some View {
        if let diagnostics = server.storageDiagnostics {
            Section {
                if diagnostics.categoriesComplete == true {
                    ForEach(diagnostics.categories ?? []) { category in
                        LabeledContent(category.title) {
                            VStack(alignment: .trailing, spacing: 1) {
                                Text(category.sizeText ?? ServerFormat.dash)
                                    .monospacedDigit()
                                Text("Engine reclaimable \(category.reclaimableText ?? ServerFormat.dash)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                } else {
                    Text("Docker storage totals unavailable.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if diagnostics.usesContainerd == true {
                    LabeledContent("Containerd Blobs", value: diagnostics.blobText ?? ServerFormat.dash)
                }
            } header: {
                Text(diagnostics.isFresh() ? "Container Storage" : "Container Storage · Earlier Reading")
            } footer: {
                Text("Readings overlap, so do not add them.\u{00A0} Engine reclaimable is not a cleanup recommendation.")
            }
        }
    }

    @ViewBuilder
    private var toolsSection: some View {
        if let tools = server.tools, !tools.isEmpty {
            Section("Tools") {
                ForEach(tools) { tool in
                    HStack(alignment: .top, spacing: 8) {
                        Circle()
                            .fill(toolColor(tool.state))
                            .frame(width: 8, height: 8)
                            .padding(.top, 5)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(tool.name)
                                .font(.subheadline)
                            if let reason = tool.reason, tool.state != "running" {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        Spacer(minLength: 8)
                        Text(toolStateText(tool))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func toolStateText(_ tool: CompanionServerTool) -> String {
        if tool.state == "running", let count = tool.count, count > 1 {
            return "\(tool.stateText) (\(count))"
        }
        return tool.stateText
    }

    private func toolColor(_ state: String) -> Color {
        switch state {
        case "running": return .green
        case "unknown": return .orange
        default: return .secondary
        }
    }

    @ViewBuilder
    private var processesSection: some View {
        if let processes = server.processes(for: processRanking) {
            Section("Top Server Processes") {
                if processes.isEmpty {
                    Text("No processes in the server's latest reading.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    let ranked = processRanking.ranked(processes)
                    VStack(alignment: .leading, spacing: 6) {
                        ServerProcessRankingPicker(title: "Rank Processes By", ranking: $processRanking)
                        processSampleCount(processes.count)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        if ranked == nil {
                            Text("\(processRanking.title) ranking is unavailable for this reading.\u{00A0} Showing sample order.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(ranked ?? processes) { process in
                        ServerProcessRow(process: process, ranking: processRanking, host: server.host, controls: controls)
                    }
                }
            }
        }
    }

    private func processSampleCount(_ shown: Int) -> Text {
        if let count = server.processCount, count > shown {
            Text("Showing \(shown) of \(count) sampled processes")
        } else if shown == 1 {
            Text("Showing 1 sampled process")
        } else {
            Text("Showing \(shown) sampled processes")
        }
    }

    @ViewBuilder
    private var workloadsSection: some View {
        if let workloads = server.workloads, !workloads.isEmpty {
            Section("Coolify Workloads") {
                ForEach(workloads) { workload in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(workloadColor(workload))
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(workload.name)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text([workload.type, workload.status].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            if let reason = workload.protectionReason, !reason.isEmpty {
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                            }
                        }
                        Spacer(minLength: 8)
                        Text(workload.cpuText ?? ServerFormat.dash)
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Text(workload.memoryText ?? ServerFormat.dash)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(minWidth: 56, alignment: .trailing)
                        ServerWorkloadMenu(workload: workload, host: server.host, controls: controls)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func workloadColor(_ workload: CompanionServerWorkload) -> Color {
        switch workload.isHealthy {
        case true?: return .green
        case false?: return .orange
        case nil: return .secondary
        }
    }
}

/// A reading with a bar.  With no number there is no bar and a dash: an empty
/// bar would read as an idle machine.
private struct MeterRow: View {
    let title: String
    let value: String?
    let percent: Double?
    let severity: String?
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline)
                Spacer(minLength: 8)
                Text(value ?? ServerFormat.dash)
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(value == nil ? Color.secondary : Color.primary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            if let percent {
                ProgressView(value: min(max(percent / 100, 0), 1))
                    .tint(ServerFormat.color(severity))
            }
            Text(detail ?? ServerFormat.dash)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ServerProcessRankingPicker: View {
    static let storageKey = "hoghunter.ios.serverProcessRanking"

    var title: LocalizedStringKey
    @Binding var ranking: CompanionServerProcess.Ranking
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let picker = Picker(title, selection: $ranking) {
            ForEach(CompanionServerProcess.Ranking.allCases, id: \.self) { ranking in
                Text(ranking.title).tag(ranking)
            }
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
}

private struct ServerProcessRow: View {
    var process: CompanionServerProcess
    var ranking: CompanionServerProcess.Ranking
    var host: String?
    var controls: ServerRowControls

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text(process.name)
                    .font(.subheadline.weight(.medium))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        processMetric("CPU", value: process.cpuText, isRanked: ranking == .cpu)
                        processMetric("Memory", value: process.memoryText, isRanked: ranking == .memory)
                    }
                    .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 2) {
                        processMetric("CPU", value: process.cpuText, isRanked: ranking == .cpu)
                        processMetric("Memory", value: process.memoryText, isRanked: ranking == .memory)
                    }
                }
                if let caption = processCaption(process) {
                    Text(caption)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            ServerProcessMenu(process: process, host: host, controls: controls)
        }
    }

    private func processMetric(_ label: String, value: String?, isRanked: Bool) -> some View {
        Text("\(label) \(value ?? ServerFormat.dash)")
            .font(.caption.weight(isRanked ? .semibold : .regular).monospacedDigit())
            .foregroundStyle(isRanked ? .primary : .secondary)
            .accessibilityLabel(Text("\(label) \(value ?? "Unavailable")"))
    }

    private func processCaption(_ process: CompanionServerProcess) -> String? {
        var parts = [process.container ?? process.owner].compactMap { $0 }
        if let swap = process.swapText { parts.append("Swap \(swap)") }
        if process.isTamed == true { parts.append("Tamed") }
        if let reason = process.protectionReason { parts.append(reason) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// The server's resource summary on the combined Overview tab.
struct ServerOverviewSummary: View {
    var server: CompanionServerStatus
    /// True when the reading has a number to draw, so the Overview never
    /// shows a section of dashes.
    static func hasNumbers(_ server: CompanionServerStatus) -> Bool {
        server.cpu != nil || server.memory != nil || server.devices?.isEmpty == false
    }

    var body: some View {
        let isStale = server.resolvedState() == .stale
        if isStale || Self.hasNumbers(server) {
            Section("Server") {
                if isStale {
                    Text("This reading is stale.\u{00A0} The numbers are what the Mac last saw \(ServerFormat.age(server.generatedAt)).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if server.cpu != nil {
                    MeterRow(title: "CPU", value: server.cpu?.percentText, percent: server.cpu?.percent, severity: server.cpu?.severity, detail: cpuDetail)
                }
                if server.memory != nil {
                    MeterRow(title: "RAM", value: server.memory?.percentText, percent: server.memory?.percent, severity: server.memory?.severity, detail: server.memory?.detail)
                }
                if let disk = server.devices?.first {
                    MeterRow(title: disk.title, value: disk.usedText, percent: disk.usedPercent, severity: disk.severity, detail: ServerFormat.diskDetail(disk))
                }
            }
        }
    }

    private var cpuDetail: String {
        let cores = server.cpu?.cores.map { "\($0) cores" } ?? "\(ServerFormat.dash) cores"
        return "\(cores) · 1m load \(server.cpu?.loadText ?? ServerFormat.dash)"
    }
}

/// The compact Server ranking uses the same choice and commands as Server Activity.
struct ServerOverviewActivity: View {
    var server: CompanionServerStatus
    var controls: ServerRowControls
    @AppStorage(ServerProcessRankingPicker.storageKey) private var processRanking = CompanionServerProcess.Ranking.cpu

    var body: some View {
        if let processes = server.processes(for: processRanking), !processes.isEmpty {
            let ranked = processRanking.ranked(processes)
            Section("Server Top Activity") {
                ServerProcessRankingPicker(title: "Rank Server Activity By", ranking: $processRanking)
                if ranked == nil {
                    Text("\(processRanking.title) ranking is unavailable for this reading.\u{00A0} Showing sample order.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                ForEach((ranked ?? processes).prefix(3)) { process in
                    ServerProcessRow(process: process, ranking: processRanking, host: server.host, controls: controls)
                }
            }
        }
    }
}

// MARK: - Server Controls

/// One finished server action, for the result sheet.
struct ServerActionOutcome: Identifiable {
    let id = UUID()
    let title: String
    let response: CompanionServerActionResponse

    static func strategyTitle(_ id: String) -> String {
        switch id {
        case CompanionServerControl.packageCacheStrategy: return "Package Cache"
        case CompanionServerControl.rotatedLogsStrategy: return "Rotated Backup Logs"
        case CompanionServerControl.buildCacheStrategy: return "Docker Build Cache"
        case CompanionServerControl.fleetScratchStrategy: return "Fleet Scratch"
        case CompanionServerControl.fleetAgentCacheStrategy: return "Fleet Agent Caches"
        case CompanionServerControl.fleetLaneDepsStrategy: return "Idle Lane Dependencies"
        case CompanionServerControl.imageStrategy: return "Unused Docker Images"
        default: return id
        }
    }
}

/// Whether the rows may offer their actions on this link.
@MainActor
struct ServerRowControls {
    let snapshot: CompanionSnapshot
    let model: CompanionModel

    var enabled: Bool {
        let live = model.snapshot ?? snapshot
        return live.remoteServerControlAllowed == true && live.server?.resolvedState() == .ok
            && model.serverControlsReachable && !model.isRunningServerAction
    }
}

/// Says why the actions are missing, rather than offering ones that would fail.
private struct ServerControlNote: View {
    let snapshot: CompanionSnapshot
    let model: CompanionModel

    var body: some View {
        if snapshot.remoteServerControlAllowed == false {
            note(icon: "lock", title: "Server Controls Are Off", text: CompanionServerControl.optInNote)
        } else if snapshot.remoteServerControlAllowed == true, !model.serverControlsReachable {
            note(icon: "network.slash", title: "Server Controls Need Tailscale", text: CompanionServerControl.tailscaleOnlyNote)
        } else if snapshot.remoteServerControlAllowed == true, snapshot.server?.resolvedState() != .ok {
            note(icon: "arrow.clockwise", title: "Refresh to Use Row Actions", text: CompanionModel.serverActionsNeedFreshReading)
        }
    }

    private func note(icon: String, title: String, text: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 4) {
                Label(title, systemImage: icon)
                    .font(.subheadline.weight(.semibold))
                Text(text)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

struct PendingServerProcessAction: Equatable {
    let row: CompanionServerProcess
    let action: String

    /// Named for what it does, on the button and in the title.
    var buttonTitle: String {
        switch action {
        case "quit": return "Stop Process"
        case "forceQuit": return "Force Quit Process"
        case "tame": return "Tame Process"
        case "untame": return "Restore Priority"
        default: return "Sample Process"
        }
    }

    var isDestructive: Bool { action == "quit" || action == "forceQuit" }

    var message: String {
        switch action {
        case "tame", "untame":
            return "This changes scheduling priority and may affect response times.\u{00A0} The server rechecks the process identity and its protections before acting."
        case "sample":
            return "This reads the process's kernel counters for 3 seconds and changes nothing.\u{00A0} The result can name server internals."
        default:
            if row.container != nil {
                return "This interrupts a server workload and may lose unsaved work.\u{00A0} The server rechecks the process identity and its protections before acting."
            }
            return "Unsaved work may be lost.\u{00A0} The server rechecks the process identity and its protections before acting."
        }
    }
}

/// The confirmation every process action goes through.
private struct ServerProcessConfirmation: ViewModifier {
    @Binding var pending: PendingServerProcessAction?
    let host: String?
    let model: CompanionModel

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "\(pending?.buttonTitle ?? "Act On") \(pending?.row.name ?? "Process") on \(host ?? "the Server")?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let confirmed = pending {
                Button(confirmed.buttonTitle, role: confirmed.isDestructive ? .destructive : nil) {
                    pending = nil
                    Task { await model.runServerAction(.process(rowId: confirmed.row.id, action: confirmed.action), rowName: confirmed.row.name) }
                }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text(pending?.message ?? "")
        }
    }
}

private struct ServerProcessMenu: View {
    let process: CompanionServerProcess
    let host: String?
    let controls: ServerRowControls
    @State private var pending: PendingServerProcessAction?

    private static let titles = [("quit", "Stop Process…"), ("forceQuit", "Force Quit Process…"), ("tame", "Tame Process…"), ("untame", "Restore Priority…"), ("sample", "Sample Process…")]

    var body: some View {
        // A protected row has no actions, so it has no button at all.
        if controls.snapshot.remoteServerControlAllowed == true, process.actions?.isEmpty == false {
            Menu {
                ForEach(Self.titles, id: \.0) { action, title in
                    if process.actions?.contains(action) == true {
                        Button(title, role: action == "quit" || action == "forceQuit" ? .destructive : nil) {
                            pending = PendingServerProcessAction(row: process, action: action)
                        }
                    }
                }
            } label: {
                Label("Actions for \(process.name)", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(!controls.enabled)
            .modifier(ServerProcessConfirmation(pending: $pending, host: host, model: controls.model))
        }
    }
}

private struct ServerWorkloadMenu: View {
    let workload: CompanionServerWorkload
    let host: String?
    let controls: ServerRowControls
    @State private var pendingAction: String?

    private func buttonTitle(_ action: String?) -> String {
        action == "stop" ? "Stop Workload" : "Restart Workload"
    }

    var body: some View {
        if controls.snapshot.remoteServerControlAllowed == true, workload.actions?.isEmpty == true {
            // A protected workload offers nothing.  The Mac keeps a disabled
            // menu with the reason as its help; the phone keeps a menu that
            // says the same thing.
            Menu {
                Button(workload.protectionReason ?? "No actions are offered for this workload.") {}
                    .disabled(true)
            } label: {
                Label("No actions for \(workload.name)", systemImage: "lock")
                    .labelStyle(.iconOnly)
            }
            .accessibilityHint(workload.protectionReason ?? "Protected")
        } else if controls.snapshot.remoteServerControlAllowed == true, workload.actions?.isEmpty == false {
            Menu {
                if workload.actions?.contains("stop") == true {
                    Button("Stop Workload…", role: .destructive) { pendingAction = "stop" }
                }
                if workload.actions?.contains("restart") == true {
                    Button("Restart Workload…") { pendingAction = "restart" }
                }
            } label: {
                Label("Actions for \(workload.name)", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
            }
            .disabled(!controls.enabled)
            .confirmationDialog(
                "\(buttonTitle(pendingAction)) \(workload.name) on \(host ?? "the Server")?",
                isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
                titleVisibility: .visible
            ) {
                if let action = pendingAction {
                    Button(buttonTitle(action), role: .destructive) {
                        pendingAction = nil
                        Task { await controls.model.runServerAction(.workload(rowId: workload.id, action: action), rowName: workload.name) }
                    }
                }
                Button("Cancel", role: .cancel) { pendingAction = nil }
            } message: {
                Text("This interrupts the server workload and may lose unsaved work.\u{00A0} Coolify may restart workloads it is configured to keep alive, and changed or protected containers are refused.")
            }
        }
    }
}

/// The Mac's Include in Mac Maintenance switch, beside server maintenance.  It
/// is the Maintain tab's remote server step: the same row, the same
/// confirmation and the same POST /v1/maintain/settings call, and it shows only
/// where the Maintain tab would let the switch be used.
private struct IncludeInMacMaintenanceSection: View {
    let snapshot: CompanionSnapshot
    @Bindable var model: CompanionModel
    @State private var pendingChange: PendingMaintainChange?

    private var live: CompanionSnapshot { model.snapshot ?? snapshot }
    private var step: CompanionMaintainStepSetting? {
        live.maintain?.stepSettings?.first(where: { $0.stepId == Self.stepId })
    }

    static let stepId = "coolify_remote"

    var body: some View {
        if live.remoteMaintainAllowed == true, let step {
            Section {
                Toggle("Include in Mac Maintenance", isOn: Binding(
                    get: { step.isEnabled },
                    set: { pendingChange = MaintainView.stepChange(step, turningOn: $0, host: live.hostName) }
                ))
                .disabled(model.isApplyingMaintainSettings)
                .confirmationDialog(
                    pendingChange?.title ?? "",
                    isPresented: Binding(get: { pendingChange != nil }, set: { if !$0 { pendingChange = nil } }),
                    titleVisibility: .visible
                ) {
                    if let change = pendingChange {
                        Button(change.confirmLabel) {
                            pendingChange = nil
                            Task { await model.updateMaintainSettings(change.update) }
                        }
                    }
                    Button("Cancel", role: .cancel) { pendingChange = nil }
                } message: {
                    Text(pendingChange?.message ?? "")
                }
                // A refusal, an unreachable Mac or a failed request lands in
                // maintainSettingsError; show it as the Maintain tab does, so
                // the switch does not snap back without a word.
                .alert(
                    "Could Not Change That",
                    isPresented: Binding(
                        get: { model.maintainSettingsError != nil },
                        set: { if !$0 { model.maintainSettingsError = nil } }
                    )
                ) {
                    Button("OK", role: .cancel) { model.maintainSettingsError = nil }
                } message: {
                    Text(model.maintainSettingsError ?? "")
                }
            } footer: {
                Text("Uses the Mac's maintenance schedule, and the server's own schedule is unchanged.\u{00A0} Manual actions work with this option off.")
            }
        }
    }
}

private struct ServerDiskCleanerView: View {
    let snapshot: CompanionSnapshot
    let model: CompanionModel

    private var live: CompanionSnapshot { model.snapshot ?? snapshot }

    var body: some View {
        List {
            if case .available(let server) = live.serverAccess, let host = server.host,
               server.hasReading, host == snapshot.server?.host {
                ServerCleanerControls(snapshot: live, model: model)
                ServerCleanupSchedule(server: server)
            } else {
                Text("Return to Server and refresh its reading to use the Disk Cleaner.")
                    .foregroundStyle(.secondary)
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("Server Disk Cleaner")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ServerCleanerControls: View {
    let snapshot: CompanionSnapshot
    let model: CompanionModel
    var showsTitle = false

    @State private var selected: Set<String> = [
        CompanionServerControl.packageCacheStrategy,
        CompanionServerControl.rotatedLogsStrategy,
        CompanionServerControl.buildCacheStrategy,
    ]
    @State private var pendingRequest: ServerCleanupSelection?
    @State private var pendingImageRequest: ServerCleanupSelection?
    @State private var confirmScan = false
    @State private var confirmCleanup = false
    @State private var confirmImages = false
    @State private var confirmationNote: String?

    private var live: CompanionSnapshot { model.snapshot ?? snapshot }
    private var chosen: [String] { CompanionServerControl.strategies.filter(selected.contains) }
    private var enabled: Bool {
        live.remoteServerControlAllowed == true && model.serverControlsReachable && !model.isRunningServerAction
    }

    private var canScan: Bool { enabled && live.server?.resolvedState() == .ok }
    private var canClean: Bool { canScan && live.server?.maintenanceTargetID != nil }

    var body: some View {
        if showsTitle {
            Section {
                Text("Server Disk Cleaner").font(.headline)
            }
        }

        if live.remoteServerControlAllowed == true {
            Section {
                ForEach(CompanionServerControl.strategies, id: \.self) { strategy in
                    Toggle(ServerActionOutcome.strategyTitle(strategy), isOn: Binding(
                        get: { selected.contains(strategy) },
                        set: { if $0 { selected.insert(strategy) } else { selected.remove(strategy) } }
                    ))
                    .disabled(!enabled)
                }

                Button("Scan Server") {
                    pendingRequest = selectionForConfirmation()
                    confirmScan = pendingRequest != nil
                }
                .disabled(!canScan || chosen.isEmpty)
                .confirmationDialog(
                    "Scan \(pendingRequest?.host ?? "Server")?",
                    isPresented: $confirmScan,
                    titleVisibility: .visible,
                    presenting: pendingRequest
                ) { request in
                    Button("Scan Server") { run(mode: "scan", selection: request) }
                    Button("Cancel", role: .cancel) {}
                } message: { request in
                    Text("A scan checks what is eligible for \(request.titles) and leaves server files unchanged.")
                }

                Button("Clean Selected Items…", role: .destructive) {
                    guard canClean else { return }
                    pendingRequest = selectionForConfirmation()
                    confirmCleanup = pendingRequest != nil
                }
                .disabled(!canClean || chosen.isEmpty)
                .confirmationDialog(
                    "Clean \(pendingRequest?.host ?? "Server")?",
                    isPresented: $confirmCleanup,
                    titleVisibility: .visible,
                    presenting: pendingRequest
                ) { request in
                    if request.includesImages {
                        Button("Continue…", role: .destructive) {
                            // Wait for the confirmation dialog to finish dismissing.
                            Task {
                                try? await Task.sleep(for: .milliseconds(400))
                                pendingImageRequest = request
                                confirmImages = true
                            }
                        }
                    } else {
                        Button("Clean Selected Items", role: .destructive) {
                            run(mode: "run", selection: request)
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { request in
                    Text("This permanently removes eligible items for \(request.titles), even when disk pressure is low.\u{00A0} The server rechecks age, current use, protection markers and the cleanup lock.")
                }
                .alert("Remove Unused Docker Images?", isPresented: $confirmImages, presenting: pendingImageRequest) { request in
                    Button("Remove Images and Clean", role: .destructive) {
                        run(mode: "run", selection: request, acknowledged: true)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: { _ in
                    Text("Removing old untagged images can remove local rollback options and require downloading or rebuilding them again.")
                }

                if model.isRunningServerAction {
                    ProgressView("Server Action in Progress")
                }
                if let confirmationNote {
                    Text(confirmationNote)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if live.server?.maintenanceTargetID == nil {
                    Text("Update Hog Hunter on your Mac to clean the server from iPhone.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("On-Demand Cleanup")
            } footer: {
                if !model.serverControlsReachable {
                    Text(CompanionServerControl.tailscaleOnlyNote)
                } else if live.server?.resolvedState() != .ok {
                    Text("Return to Server and refresh the reading before scanning or cleaning.")
                } else {
                    Text("Eligible items must meet age and usage checks.\u{00A0} Containers, volumes and active logs are protected.")
                }
            }
        } else {
            Section("On-Demand Cleanup") {
                Text(live.remoteServerControlAllowed == false
                     ? CompanionServerControl.optInNote
                     : "This Mac hasn’t reported whether server controls are available.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func selectionForConfirmation() -> ServerCleanupSelection? {
        guard canScan, let server = live.server, let host = server.host, !chosen.isEmpty else { return nil }
        confirmationNote = nil
        return ServerCleanupSelection(host: host, targetID: server.maintenanceTargetID, strategies: chosen)
    }

    private func run(mode: String, selection: ServerCleanupSelection, acknowledged: Bool = false) {
        Task {
            guard canScan, let server = live.server, server.host == selection.host,
                  server.maintenanceTargetID == selection.targetID, mode == "scan" || selection.targetID != nil else {
                confirmationNote = "The server reading or connection changed.\u{00A0} Refresh the reading and review your selection again."
                return
            }
            await model.runServerAction(
                .maintain(
                    mode: mode,
                    strategies: selection.strategies,
                    imageRemovalAcknowledged: acknowledged,
                    targetID: selection.targetID
                ),
                rowName: mode == "scan" ? "Server Scan" : "Server Disk Cleaner"
            )
        }
    }
}

/// The server and strategies the user saw when opening the confirmation.
private struct ServerCleanupSelection {
    let host: String
    let targetID: UUID?
    let strategies: [String]

    var includesImages: Bool { strategies.contains(CompanionServerControl.imageStrategy) }
    var titles: String { strategies.map(ServerActionOutcome.strategyTitle).formatted(.list(type: .and)) }
}

private struct ServerCleanupSchedule: View {
    var server: CompanionServerStatus

    private var maintenance: CompanionServerMaintenance? { server.maintenance }
    private var isCurrent: Bool { server.resolvedState() == .ok }

    var body: some View {
        Section {
            if let percent = maintenance?.thresholdUsedPercent, let free = maintenance?.thresholdFreeBytes {
                Text("The server’s scheduled cleanup runs when the disk is at least \(percent.formatted())% used or has less than \(Self.bytes(free)) free.")
            } else {
                Text("The Mac hasn’t reported the server’s disk pressure threshold.")
                    .foregroundStyle(.secondary)
            }

            if let run = maintenance?.lastScheduledRun {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Latest Recorded Scheduled Run").font(.subheadline.weight(.semibold))
                    runDetail(run)
                }
            } else {
                Text("No scheduled run in the reported history.")
                    .foregroundStyle(.secondary)
            }
        } header: {
            Text(isCurrent ? "Scheduled Cleanup" : "Scheduled Cleanup (Cached)")
        } footer: {
            Text("The server owns this schedule.\u{00A0} Whether the scheduler is enabled or healthy is unknown.\u{00A0} Unused Docker images require on-demand cleanup.")
        }

        if let runs = maintenance?.history {
            Section(isCurrent ? "Recent Server Runs" : "Recent Server Runs (Cached)") {
                if runs.isEmpty {
                    Text("No server cleanup runs in the reported history.")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(runs.prefix(5).enumerated()), id: \.offset) { _, run in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(Self.modeTitle(run.mode))
                                .font(.subheadline.weight(.semibold))
                            runDetail(run)
                        }
                    }
                }
            }
        }
    }

    private func runDetail(_ run: CompanionServerMaintenanceRun) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(run.finishedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Time unknown")
            Text(Self.detail(run))
        }
        .font(.subheadline)
        .foregroundStyle(.secondary)
        .accessibilityElement(children: .combine)
    }

    private static func modeTitle(_ mode: String?) -> String {
        switch mode {
        case "scheduled": "Scheduled"
        case "run": "On Demand"
        default: "Run Type Unknown"
        }
    }

    private static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: value, countStyle: .memory)
    }

    private static func detail(_ run: CompanionServerMaintenanceRun) -> String {
        var parts = [run.outcomeTitle]
        if let delta = run.observedFreeDeltaBytes {
            if delta > 0 { parts.append("\(bytes(delta)) more available") }
            else if delta < 0 { parts.append("\(bytes(Int64(clamping: delta.magnitude))) less available") }
        }
        if let removed = run.removedCount, removed > 0 { parts.append("\(removed) removed") }
        else if let candidates = run.candidateCount, candidates > 0 { parts.append("\(candidates) eligible") }
        return parts.joined(separator: " · ")
    }
}

/// What came back.  A sample or a scan can name server internals, and it is
/// shown here and kept nowhere.
struct ServerActionResultView: View {
    let outcome: ServerActionOutcome
    @Environment(\.dismiss) private var dismiss

    private var result: CompanionServerActionOutcome { outcome.response.outcome }

    private var icon: String {
        switch result {
        case .done: return "checkmark.circle.fill"
        case .partial: return "circle.lefthalf.filled"
        case .unknown: return "questionmark.circle.fill"
        case .noWork: return "minus.circle.fill"
        case .refused: return "xmark.circle.fill"
        }
    }

    private var tint: Color {
        switch result {
        case .done: return .green
        case .noWork: return .secondary
        case .partial, .unknown, .refused: return .orange
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Label(result.headline, systemImage: icon)
                        .font(.headline)
                        .foregroundStyle(tint)
                    Text(outcome.response.displayText)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                if let sample = outcome.response.sampleText {
                    Section("Process Sample") {
                        Text(sample)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                    }
                }
                if let maintenance = outcome.response.maintenance {
                    Section("Strategies") {
                        ForEach(maintenance.strategies) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title)
                                    .font(.subheadline)
                                Text(row.detail)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                    if maintenance.mode == "scan" {
                        Section {
                            let hasSubtotal = maintenance.reclaimableComplete == false && maintenance.reclaimableBytesText != nil
                            LabeledContent(
                                hasSubtotal ? "Sized Items Only" : "Eligible Candidate Size",
                                value: maintenance.reclaimableBytesText ?? "Unavailable"
                            )
                            if maintenance.reclaimableComplete == false {
                                Text("Some candidate sizes are unavailable.")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                        } footer: {
                            Text("Docker candidates can share layers.\u{00A0} Available space can change by a different amount after cleanup.")
                        }
                    } else {
                        Section {
                            LabeledContent("Removed File Bytes", value: maintenance.removedBytesText ?? ServerFormat.dash)
                            LabeledContent("Available Space Change", value: maintenance.observedChangeText ?? ServerFormat.dash)
                        } footer: {
                            Text("Available space also changes with other server activity, and Docker requests do not prove physical bytes reclaimed.")
                        }
                    }
                }
            }
            .navigationTitle(outcome.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
