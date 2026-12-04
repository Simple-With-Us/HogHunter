import SwiftUI

/// All mutations require an explicit choice and a current identity supplied by the server.
struct ServerProcessActions: View {
    let process: VPSProcess
    let host: String
    @ObservedObject var control: ServerControl
    /// The shared maintenance control, so the menu stays disabled while a
    /// server maintenance run holds the server.  Defaults to a fresh one,
    /// which is never working, for previews.
    @ObservedObject var maintenance: ServerMaintenanceControl = ServerMaintenanceControl()
    /// Whether the row carries its own Quit… button before the menu, as the
    /// compact activity columns do.
    var showsStopButton = false
    var readingIsStale = false
    var menuSize: RowActionMenuSize = .regular
    var didAct: () -> Void = {}
    var showSample: (ProcessSampleReport) -> Void
    @State private var pending: PendingAction?

    /// Either shared control working refuses a new action.
    private var busy: Bool { control.isWorking || maintenance.isWorking }

    private enum Action: String, CaseIterable {
        case quit
        case forceQuit = "force-quit"
        case tame
        case untame

        var title: String {
            switch self {
            case .quit: return "Quit"
            case .forceQuit: return "Force Quit"
            case .tame: return "Tame"
            case .untame: return "Restore Priority"
            }
        }
    }

    private struct PendingAction {
        let action: Action
        let process: VPSProcess
        let host: String
    }

    private var unavailableReason: String? {
        if readingIsStale { return "Refresh the server reading to use process actions." }
        if busy { return "A server action is in progress." }
        if !process.can(action: "sample") && !Action.allCases.contains(where: { process.can(action: $0.rawValue) }) {
            return process.protectionReason ?? "No actions are available for this process."
        }
        return nil
    }

    var body: some View {
        HStack(spacing: 3) {
            if showsStopButton {
                Button("Quit…") { prepare(.quit) }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(unavailableReason != nil || !process.can(action: Action.quit.rawValue))
                    .help(unavailableReason ?? process.protectionReason ?? "Ask this server process to quit after confirmation")
                    .accessibilityLabel("Quit \(process.name) on server")
            }
            RowActionMenu(accessibilityLabel: "Actions for \(process.name) on the server",
                          unavailableReason: unavailableReason, size: menuSize) {
                actionItems
            }
        }
        .confirmationDialog(
            "\(pending?.action.title ?? "Change") \(pending?.process.name ?? process.name) On Server?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let confirmed = pending {
                let action = confirmed.action
                Button(action.title, role: action == .quit || action == .forceQuit ? .destructive : nil) {
                    pending = nil
                    Task {
                        guard !busy, !readingIsStale, confirmed.host == host, confirmed.process.id == process.id,
                              process.can(action: action.rawValue) else { return }
                        let process = confirmed.process
                        let interruptsWorkload = !(process.container ?? "").isEmpty
                        switch action {
                        case .quit, .forceQuit:
                            await control.stop(process: process, host: confirmed.host, force: action == .forceQuit,
                                               allowWorkloadInterruption: interruptsWorkload)
                        case .tame:
                            await control.tame(process: process, host: confirmed.host, allowWorkloadInterruption: interruptsWorkload)
                        case .untame:
                            await control.untame(process: process, host: confirmed.host, allowWorkloadInterruption: interruptsWorkload)
                        }
                        didAct()
                    }
                }
                .disabled(unavailableReason != nil || !process.can(action: action.rawValue))
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            if pending?.action == .tame || pending?.action == .untame {
                Text("This changes scheduling priority and may affect response times.\u{00A0} The server rechecks the process identity and its protections before acting.")
            } else if !(pending?.process.container ?? "").isEmpty {
                Text("This interrupts a server workload and may lose unsaved work.\u{00A0} The server rechecks the process identity and its protections before acting.")
            } else {
                Text("Unsaved work may be lost.\u{00A0} The server rechecks the process identity and its protections before acting.")
            }
        }
    }

    @ViewBuilder
    private var actionItems: some View {
        Button("Quit…") { prepare(.quit) }.disabled(!process.can(action: Action.quit.rawValue))
        Button("Force Quit…", role: .destructive) { prepare(.forceQuit) }
            .disabled(!process.can(action: Action.forceQuit.rawValue))
        Divider()
        tameButtons
        Button("Sample for 3 Seconds") {
            Task {
                guard !busy, !readingIsStale, process.can(action: "sample") else { return }
                await control.sample(process: process, host: host)
                if let text = control.lastSampleText {
                    showSample(ProcessSampleReport(
                        title: "Server Process Sample",
                        detail: "A three-second kernel-counter reading of \(process.name).\u{00A0} It excludes command arguments and environment values.",
                        text: text
                    ))
                }
            }
        }
        .disabled(!process.can(action: "sample"))
    }

    private func prepare(_ action: Action) {
        guard !busy, !readingIsStale, process.can(action: action.rawValue) else { return }
        pending = PendingAction(action: action, process: process, host: host)
    }

    /// The tame choice for what the Mac knows: a tamed process offers only
    /// the restore, an untamed one only the tame, and an unknown priority
    /// offers both rather than guessing.  The phone's builder applies the
    /// same rule to the actions it sends.
    @ViewBuilder
    private var tameButtons: some View {
        switch process.tameState {
        case .tamed:
            Button("Restore Priority…") { prepare(.untame) }
                .disabled(!process.can(action: Action.untame.rawValue))
        case .untamed:
            Button("Tame…") { prepare(.tame) }
                .disabled(!process.can(action: Action.tame.rawValue))
        case .unknown:
            Button("Tame…") { prepare(.tame) }
                .disabled(!process.can(action: Action.tame.rawValue))
                .help("Priority Unknown.\u{00A0} The server did not report a priority for this process.")
            Button("Restore Priority…") { prepare(.untame) }
                .disabled(!process.can(action: Action.untame.rawValue))
                .help("Priority Unknown.\u{00A0} The server did not report a priority for this process.")
        }
    }
}

struct ServerWorkloadActions: View {
    let resource: VPSCoolifyResource
    let host: String
    @ObservedObject var control: ServerControl
    /// The shared maintenance control, so the menu stays disabled while a
    /// server maintenance run holds the server.  Defaults to a fresh one,
    /// which is never working, for previews.
    @ObservedObject var maintenance: ServerMaintenanceControl = ServerMaintenanceControl()
    var readingIsStale = false
    var didAct: () -> Void = {}
    @State private var pending: PendingAction?

    /// Either shared control working refuses a new action.
    private var busy: Bool { control.isWorking || maintenance.isWorking }

    private enum Action: String {
        case stop = "Stop"
        case restart = "Restart"

        var permission: String { rawValue.lowercased() }
    }

    private struct PendingAction {
        let action: Action
        let resource: VPSCoolifyResource
        let host: String
    }

    private var unavailableReason: String? {
        if readingIsStale { return "Refresh the server reading to use workload actions." }
        if busy { return "A server action is in progress." }
        if !resource.can(action: "stop") && !resource.can(action: "restart") {
            return resource.protectionReason ?? "No actions are available for this workload."
        }
        return nil
    }

    private func prepare(_ action: Action) {
        guard unavailableReason == nil, resource.can(action: action.permission) else { return }
        pending = PendingAction(action: action, resource: resource, host: host)
    }

    var body: some View {
        RowActionMenu(accessibilityLabel: "Actions for \(resource.name) on the server",
                      unavailableReason: unavailableReason) {
            Button("Stop…", role: .destructive) { prepare(.stop) }
                .disabled(!resource.can(action: Action.stop.permission))
            Button("Restart…") { prepare(.restart) }
                .disabled(!resource.can(action: Action.restart.permission))
        }
        .confirmationDialog(
            "\(pending?.action.rawValue ?? "Change") \(pending?.resource.name ?? resource.name) On Server?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let confirmed = pending {
                Button(confirmed.action.rawValue, role: .destructive) {
                    pending = nil
                    Task {
                        guard unavailableReason == nil, confirmed.host == host,
                              confirmed.resource.id == resource.id,
                              resource.can(action: confirmed.action.permission) else { return }
                        switch confirmed.action {
                        case .restart:
                            await control.restart(resource: confirmed.resource, host: confirmed.host, allowWorkloadInterruption: true)
                        case .stop:
                            await control.stop(resource: confirmed.resource, host: confirmed.host, allowWorkloadInterruption: true)
                        }
                        didAct()
                    }
                }
                .disabled(unavailableReason != nil || !resource.can(action: confirmed.action.permission))
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            Text("This interrupts the server workload and may lose unsaved work.\u{00A0} Coolify may restart workloads it is configured to keep alive; changed or protected containers are refused.")
        }
    }
}

/// The shared control's latest outcome, in its own view so a panel that
/// shows it stays subscribed without owning the control.
struct ServerControlOutcomeView: View {
    @ObservedObject var control: ServerControl
    var font: Font = .system(size: 9)
    var compact = false

    var body: some View {
        if let outcome = control.lastOutcome {
            if compact {
                switch outcome {
                case .acted(let message):
                    ActivityActionFeedbackButton(title: "Server Action Feedback", notice: message)
                case .refused(let message), .failed(let message):
                    ActivityActionFeedbackButton(title: "Server Action Feedback", error: message)
                }
            } else {
                Text(outcome.message).font(font).foregroundStyle(.secondary)
            }
        }
    }
}

/// Quick View keeps action messages one click away without taking rows from Activity.
struct ActivityActionFeedbackButton: View {
    var title: String
    var notice: String?
    var error: String?
    @State private var isPresented = false

    var body: some View {
        Button(title, systemImage: error == nil ? "info.circle" : "exclamationmark.circle.fill") {
            isPresented.toggle()
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .foregroundStyle(error == nil ? Color.secondary : Color.red)
        .help(error ?? notice ?? title)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ViewThatFits(in: .vertical) {
                details
                ScrollView(.vertical) { details }
            }
            .frame(width: 320)
            .frame(maxHeight: 180)
            .padding(12)
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error {
                Text(error).foregroundStyle(.red)
            }
            if let notice {
                Text(notice)
            }
        }
        .font(.callout)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
