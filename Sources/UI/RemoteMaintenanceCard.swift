import SwiftUI

/// Manual server cleanup is independent of whether Mac maintenance includes it.
struct RemoteMaintenanceCard: View {
    @Environment(\.openSettings) private var openSettings
    @ObservedObject var maintain: MaintainStore
    @ObservedObject var vps: VPSStatusStore
    @StateObject private var control: ServerMaintenanceControl
    @ObservedObject var serverControl: ServerControl
    @State private var selected = Set(ServerMaintenanceStrategy.defaults)
    @State private var pending: PendingMaintenanceRequest?
    @State private var requestError: String?

    @MainActor
    init(maintain: MaintainStore, control: ServerMaintenanceControl? = nil, vps: VPSStatusStore? = nil, serverControl: ServerControl? = nil) {
        self.maintain = maintain
        _vps = ObservedObject(wrappedValue: vps ?? maintain.vpsStore)
        _control = StateObject(wrappedValue: control ?? ServerMaintenanceControl())
        _serverControl = ObservedObject(wrappedValue: serverControl ?? ServerControl())
    }

    private var host: String { maintain.coolifyHost.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var hostIsCurrent: Bool { !host.isEmpty && host == vps.configuredHost }
    private var busy: Bool { control.isWorking || serverControl.isWorking || maintain.isRunningNow }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 12) {
                connection
                if !host.isEmpty {
                    Divider()
                    manualCleanup
                    Divider()
                    scheduledCleanup
                }
                if let error = maintain.lastError {
                    Text(error).foregroundStyle(.red)
                }
            }
            .font(.system(size: 11))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .onChange(of: host) { _ in
            if pending != nil {
                pending = nil
                requestError = "The server connection changed.\u{00A0} Review the selection and try again."
            } else {
                requestError = nil
            }
            selected = Set(ServerMaintenanceStrategy.defaults)
        }
        .sheet(item: $pending) { request in
            ServerMaintenanceConfirmation(request: request) { imageAcknowledged in
                pending = nil
                start(request, imageAcknowledged: imageAcknowledged)
            } cancel: { pending = nil }
        }
    }

    private var connection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Server Disk Cleaner")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if busy {
                    ProgressView()
                        .controlSize(.small)
                        .accessibilityLabel("Server actions are busy")
                }
            }
            if host.isEmpty {
                Text("Add an SSH host to scan and clean server storage.")
                    .foregroundStyle(.secondary)
            } else {
                Text(host)
                    .font(.system(size: 11, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Button(host.isEmpty ? "Configure Server…" : "Edit Connection…") {
                HogActions.openSettings(tab: .maintenance, using: openSettings)
            }
        }
    }

    private var manualCleanup: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("On-Demand Cleanup").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            Text("Scan is read-only.\u{00A0} Cleanup rechecks the selected items and protects active logs, containers and volumes.")
                .foregroundStyle(.secondary)
            ForEach(ServerMaintenanceStrategy.allCases) { strategy in
                Toggle(strategy.title, isOn: Binding(
                    get: { selected.contains(strategy) },
                    set: { if $0 { selected.insert(strategy) } else { selected.remove(strategy) } }
                ))
                .toggleStyle(.checkbox)
                .disabled(busy)
            }
            HStack {
                Button("Scan Server") {
                    if let request = makeRequest(.scan) { start(request) }
                }
                Button("Clean Selected Items…") { pending = makeRequest(.run) }
            }
            .disabled(busy || selected.isEmpty || !hostIsCurrent)

            if !hostIsCurrent {
                Text("Waiting for the server connection to update.").foregroundStyle(.secondary)
            }
            if let requestError {
                Text(requestError).foregroundStyle(.secondary)
            } else if hostIsCurrent, control.lastRequest?.host == host {
                if let message = control.message {
                    Text(message).foregroundStyle(.secondary)
                }
                if let result = control.result {
                    manualResult(result)
                }
            }
        }
    }

    private func manualResult(_ result: ServerMaintenanceResult) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            let isScan = result.mode == "scan"
            Text(isScan ? "Last Scan" : "Last On-Demand Cleanup")
                .fontWeight(.semibold)
                .accessibilityAddTraits(.isHeader)
            ForEach(result.strategies) { row in
                let strategy = ServerMaintenanceStrategy(rawValue: row.id)
                let isDocker = strategy == .buildCache || strategy == .images
                LabeledContent(strategy?.title ?? "Selected Strategy") {
                    Text(strategyDetail(row, in: result, isDocker: isDocker))
                        .multilineTextAlignment(.trailing)
                }
            }
            if isScan {
                if let estimate = result.reclaimableBytes {
                    LabeledContent(result.reclaimableComplete == true ? "Estimated Candidate Size" : "Estimated Size (Sized Items Only)") {
                        Text(HogFormat.memory(estimate.magnitude)).monospacedDigit()
                    }
                    if result.strategies.contains(where: { $0.id == ServerMaintenanceStrategy.images.rawValue && ($0.reclaimableBytes ?? 0) > 0 }) {
                        Text("Docker image sizes can include shared layers.").foregroundStyle(.secondary)
                    }
                } else {
                    Text("No candidate size estimate was reported.").foregroundStyle(.secondary)
                }
            } else {
                LabeledContent("Logical Bytes in Removed Files") {
                    Text(HogFormat.memory(result.removedFileBytes.magnitude)).monospacedDigit()
                }
                LabeledContent("Observed Available-Space Change") {
                    Text(signedBytes(result.observedFreeDeltaBytes)).monospacedDigit()
                }
                Text("Other server activity can affect the observed change.").foregroundStyle(.secondary)
            }
        }
    }

    private func strategyDetail(_ row: ServerMaintenanceResult.Strategy, in result: ServerMaintenanceResult, isDocker: Bool) -> String {
        guard row.eligibilityIsKnown(in: result.status) else { return "Eligibility unavailable" }
        let item = isDocker ? "records" : "files"
        let eligibility = "\(row.candidateCount) eligible \(item)"
        if result.mode == "scan" {
            return row.reclaimableBytes.map { "\(eligibility) · \(HogFormat.memory($0.magnitude)) estimated" } ?? eligibility
        }
        let cleanup = isDocker ? "\(row.attemptedCount) cleanup attempts" : "\(row.removedCount) files removed"
        return "\(eligibility) · \(cleanup)"
    }

    private var scheduledCleanup: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Scheduled Cleanup").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            if hostIsCurrent, let maintenance = vps.snapshot?.maintenance {
                let record = CompanionServerStatusBuilder.maintenance(maintenance)
                if vps.isStale || vps.lastReadError != nil ||
                    CompanionServerStatus.readingState(generatedAt: vps.snapshot?.generatedAtDate, now: Date()) != .ok {
                    Text("Showing the last published server reading.").foregroundStyle(.secondary)
                }
                if let used = record.thresholdUsedPercent, let free = record.thresholdFreeBytes,
                   used.isFinite, (0...100).contains(used), free >= 0 {
                    Text("Server policy checks for at least \((used / 100).formatted(.percent)) used space or less than \(HogFormat.memory(UInt64(free))) available.")
                        .foregroundStyle(.secondary)
                } else {
                    Text("The server has yet to report its disk pressure thresholds.").foregroundStyle(.secondary)
                }
                if let run = record.lastScheduledRun {
                    LabeledContent("Latest Recorded Scheduled Run") {
                        Text("\(run.outcomeTitle) · \(dateText(run.finishedAt))")
                    }
                } else if record.history != nil {
                    Text("No scheduled run in the reported history.").foregroundStyle(.secondary)
                }
                if let runs = record.history {
                    serverHistory(runs)
                } else {
                    Text("Server cleanup history has yet to be published.").foregroundStyle(.secondary)
                }
            } else {
                Text("Server schedule and history are unavailable.").foregroundStyle(.secondary)
            }
            Toggle("Include in Mac Maintenance", isOn: Binding(
                get: { maintain.isStepEnabled("coolify_remote") },
                set: { maintain.setStepEnabled("coolify_remote", enabled: $0) }
            ))
            .toggleStyle(.switch)
            .controlSize(.small)
            .help("Adds server cleanup to this Mac’s Maintenance runs.")
            Text("The server manages its own schedule independently.").foregroundStyle(.secondary)
            if !maintain.stepTogglesPersisted {
                Text("Saving Mac maintenance preference…").foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private func serverHistory(_ runs: [CompanionServerMaintenanceRun]) -> some View {
        if !runs.isEmpty {
            Text("Last Runs on the Server").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
            ForEach(Array(runs.prefix(5).enumerated()), id: \.offset) { _, run in
                LabeledContent(dateText(run.finishedAt)) {
                    Text(historyDetail(run)).multilineTextAlignment(.trailing)
                }
                .foregroundStyle(.secondary)
            }
        }
    }

    private func historyDetail(_ run: CompanionServerMaintenanceRun) -> String {
        let mode = run.mode == "scheduled" ? "Scheduled" : run.mode == "run" ? "On demand" : "Mode unknown"
        var parts = [mode, run.outcomeTitle]
        if let delta = run.observedFreeDeltaBytes, delta != 0 {
            parts.append("\(signedBytes(delta)) available")
        }
        if let removed = run.removedCount, removed > 0 {
            parts.append("\(removed) removed")
        } else if let candidates = run.candidateCount, candidates > 0 {
            parts.append("\(candidates) eligible")
        }
        return parts.joined(separator: " · ")
    }

    private func dateText(_ date: Date?) -> String {
        date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Time unknown"
    }

    private func signedBytes(_ bytes: Int64) -> String {
        (bytes < 0 ? "−" : bytes > 0 ? "+" : "") + HogFormat.memory(bytes.magnitude)
    }

    private func makeRequest(_ mode: PendingMaintenanceRequest.Mode) -> PendingMaintenanceRequest? {
        requestError = nil
        do {
            return try PendingMaintenanceRequest(host: host, mode: mode, strategies: Array(selected))
        } catch {
            requestError = "Configure a valid SSH host and select at least one category."
            return nil
        }
    }

    private func start(_ request: PendingMaintenanceRequest, imageAcknowledged: Bool = false) {
        Task {
            // Recheck the configured target and busy controls right before dispatch.
            guard hostIsCurrent, request.host == host else {
                requestError = "The server connection changed.\u{00A0} Review the selection and try again."
                return
            }
            guard !busy else {
                requestError = "Wait for the current server action or Mac Maintenance run to finish."
                return
            }
            requestError = nil
            await control.perform(request, confirmed: request.mode == .run, imageRemovalConfirmed: imageAcknowledged)
            if request.mode == .run, hostIsCurrent, request.host == host {
                vps.fetch(force: true)
            }
        }
    }
}

private struct ServerMaintenanceConfirmation: View {
    let request: PendingMaintenanceRequest
    let confirm: (Bool) -> Void
    let cancel: () -> Void
    @State private var acknowledgeImages = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Clean Selected Items?").font(.headline)
            Text(request.host).font(.system(.body, design: .monospaced))
            Text(request.strategies.map(\.title).joined(separator: ", "))
            Text("This permanently removes eligible items, even when disk pressure is low.\u{00A0} The server rechecks age, current use, protection markers and the cleanup lock.")
            if request.includesImages {
                Text("Removing old untagged images can remove local rollback options and require downloading or rebuilding them again.")
                Toggle("I Accept the Rollback and Download Consequences", isOn: $acknowledgeImages)
                    .toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Clean Selected Items", role: .destructive) { confirm(acknowledgeImages) }
                    .disabled(request.includesImages && !acknowledgeImages)
            }
        }
        .padding(20)
        .frame(width: 440)
    }
}
