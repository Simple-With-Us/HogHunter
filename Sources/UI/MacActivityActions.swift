import AppKit
import Darwin
import SwiftUI

extension HogRow {
    /// The actions the menu may offer for this row, computed locally the way
    /// the server computes them for its own processes.  Quit and Force Quit
    /// follow `canQuit`; Tame and Restore Priority follow `canTame`, and only
    /// the one that changes something is offered — Tame for a running hog,
    /// Restore Priority for a tamed one.  Prioritize follows `canTame` too:
    /// it is offered for any row that may be a Focus target, and the menu
    /// itself disables it while another target's session is running.
    /// Sample follows `canSample`.
    var allowedActions: [String] {
        var actions: [String] = []
        if canQuit { actions += ["quit", "force-quit"] }
        if canTame {
            actions.append(isTamed ? "untame" : "tame")
            actions.append("prioritize")
        }
        if canSample { actions.append("sample") }
        return actions
    }

    /// Why the destructive actions are unavailable, in the server's terms:
    /// the row's quit block reason ("system process", "owned by another
    /// user", "this app"), or nil when nothing is blocked.
    var protectionReason: String? { quitBlockReason }

    func can(action: String) -> Bool {
        allowedActions.contains(action)
    }

    /// Sampling reads a process instead of stopping it, so the quit denylist
    /// does not apply: Finder, the Dock, and other protected names may still
    /// be sampled.  The gate is per member and uses the same readiness check
    /// the action itself runs — `ProcessControl.sampleChoice` over a single
    /// key — so a grouped row keeps its Sample action whenever any member
    /// can be sampled, even when the first key cannot (Hog Hunter itself,
    /// PID 1 and below, a recycled pid, another user's process).  History
    /// rows have no keys, so they never offer Sample.  The check probes the
    /// kernel, so callers that render UI compute it once per render and
    /// share the result (see MacProcessActions.body).
    var canSample: Bool {
        keys.contains { key in
            if case .ready = ProcessControl.sampleChoice(members: [key], fallbackName: name) {
                return true
            }
            return false
        }
    }
}

/// The Mac counterpart of ServerProcessActions: the same five actions for a
/// process on this machine, gated locally instead of by the server.  Every
/// action re-checks the process identity at the moment it runs (see
/// ProcessControl), so a pid recycled since the last sample is never
/// signalled, reniced, or sampled by mistake.  Reveal in Finder and Copy PID
/// ride along below the five, carried over from the quick panel's first Mac
/// actions menu (#369) so nothing it offered is lost.
struct MacProcessActions<RowContent: View>: View {
    enum Presentation {
        case quickView
        case activity
    }

    let row: HogRow
    /// Used to run the actions and to report a failed sample; the row does
    /// not observe it, so a store update never redraws the list.
    let store: HogStore
    var presentation: Presentation
    var showSample: ((ProcessSampleReport) -> Void)? = nil
    /// When set, Quit… and Force Quit… hand the row to the owner's own
    /// confirmation instead of this row's.  A row inside a list rebuilt
    /// every tick can drop out of it, and a dialog held by the row would
    /// close with it; a confirmation held above the list stays open.
    var requestQuit: ((HogRow) -> Void)? = nil
    @ViewBuilder var rowContent: () -> RowContent
    @State private var pending: PendingAction?
    @State private var isSampling = false

    private enum Action: String, Identifiable {
        case quit, forceQuit, tame, untame, prioritize
        var id: String { rawValue }
        var title: String {
            switch self {
            case .quit: return "Quit"
            case .forceQuit: return "Force Quit"
            case .tame: return "Tame"
            case .untame: return "Restore Priority"
            case .prioritize: return "Prioritize"
            }
        }
    }

    private struct PendingAction {
        let action: Action
        let row: HogRow
    }

    var body: some View {
        HStack(spacing: 8) {
            rowContent()
            HStack(spacing: 3) {
                if presentation == .quickView {
                    Button("Quit…") { askToQuit(.quit) }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .disabled(!row.canQuit)
                        .help(row.protectionReason ?? "Ask this Mac process to quit after confirmation")
                        .accessibilityLabel("Quit \(row.name) on Mac")
                }
                // A protected row keeps its menu: Sample, Reveal in Finder
                // and Copy PID still work there, so protection is a note and
                // never disables the menu.  Only a quick-view history row,
                // which has nothing to offer, is disabled.
                RowActionMenu(accessibilityLabel: "Actions for \(row.name) on Mac",
                              unavailableReason: menuUnavailableReason,
                              note: row.protectionReason.map { "Quit is unavailable: \($0)." },
                              size: presentation == .quickView ? .compact : .regular) {
                    actionItems(actions: row.allowedActions)
                }
            }
        }
        .contextMenu {
            if presentation == .activity {
                actionItems(actions: row.allowedActions)
            }
        }
        .confirmationDialog(
            "\(pending?.action.title ?? "Change") \(pending?.row.name ?? row.name) On Mac?",
            isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
            titleVisibility: .visible
        ) {
            if let confirmed = pending {
                let action = confirmed.action
                Button(action.title, role: action == .quit || action == .forceQuit ? .destructive : nil) {
                    pending = nil
                    let row = confirmed.row
                    switch action {
                    case .quit: store.quit(row, force: false)
                    case .forceQuit: store.quit(row, force: true)
                    case .tame: store.tame(row)
                    case .untame: store.untame(row)
                    case .prioritize: store.prioritize(row)
                    }
                }
            }
            Button("Cancel", role: .cancel) { pending = nil }
        } message: {
            if pending?.action == .prioritize {
                Text(prioritizeMessage)
            } else if pending?.action == .tame {
                Text("This lowers the app's CPU priority so other apps get CPU time first.\u{00A0} Hog Hunter cannot raise the priority back afterwards — macOS only lets a privileged process do that — so the app stays slowed until it quits.\u{00A0} Hog Hunter rechecks the process identity and its protections before acting.")
            } else if pending?.action == .untame {
                Text("This asks macOS to put the app's priority back.\u{00A0} For a process Hog Hunter slowed, macOS refuses — only a privileged process can raise a priority back — so it may stay slowed until it quits, and Hog Hunter will say so plainly if it cannot put it back.")
            } else if pending?.action == .forceQuit {
                let count = max(1, pending?.row.keys.count ?? row.keys.count)
                let ends = count == 1
                    ? "Force Quit ends 1 process immediately."
                    : "Force Quit ends \(count) processes immediately."
                Text("\(ends)\u{00A0} Unsaved work is lost.\u{00A0} Hog Hunter rechecks the process identity and its protections before acting.")
            } else {
                let count = max(1, pending?.row.keys.count ?? row.keys.count)
                let included = count == 1 ? "1 process is included." : "\(count) processes are included."
                Text("Asks \(pending?.row.name ?? row.name) to quit.\u{00A0} It may show a save prompt or refuse.\u{00A0} \(included)\u{00A0} Unsaved work may be lost.\u{00A0} Hog Hunter rechecks the process identity and its protections before acting.")
            }
        }
    }

    /// What the Prioritize confirmation says, from the settings as they
    /// stand:  whose priority changes, the adjustment behind it, and how
    /// the session ends.  Read at render, so the words match the strength
    /// and duration the action will actually use.
    private var prioritizeMessage: String {
        let settings = ActivityFocusSettings.load(from: .standard)
        var text = settings.prioritizeStrength.lead
            + "\u{00A0} " + settings.prioritizeStrength.technicalDetail
        if let minutes = settings.durationMinutes {
            text += "\u{00A0} It ends on its own after \(minutes) minutes and puts every change back."
        } else {
            text += "\u{00A0} It runs until you stop it."
        }
        return text
    }

    /// A history row in the quick view has no live process and no Open
    /// Activity Monitor item, so its menu would be empty.
    private var menuUnavailableReason: String? {
        row.keys.isEmpty && presentation == .quickView ? "This row has no live process." : nil
    }

    @ViewBuilder
    private func actionItems(actions: [String]) -> some View {
        if !row.keys.isEmpty {
            Button("Quit…") { askToQuit(.quit) }
                .disabled(!actions.contains("quit"))
            Button("Force Quit…", role: .destructive) { askToQuit(.forceQuit) }
                .disabled(!actions.contains("force-quit"))
            Divider()
            if row.isTamed {
                Button("Restore Priority…") { pending = PendingAction(action: .untame, row: row) }
                    .disabled(!actions.contains("untame"))
            } else {
                Button("Tame…") { pending = PendingAction(action: .tame, row: row) }
                    .disabled(!actions.contains("tame"))
            }
            if store.focus.active?.target.pid == row.keys.first?.pid {
                // This row is the running session's target:  the one
                // active session ends here, explicitly.
                Button("End Priority") { store.endPriority() }
            } else if case .unavailable(let reason) = store.focusStartAvailability {
                // Prioritize stays visible but disabled, with the
                // backend's own reason beside it:  the feature and
                // its blocker are both on the menu, and the action is
                // never offered only to be refused at click time.
                Button("Prioritize…") { }
                    .disabled(true)
                Text("Prioritize is unavailable: \(reason)")
            } else {
                Button("Prioritize…") { pending = PendingAction(action: .prioritize, row: row) }
                    .disabled(!actions.contains("prioritize") || store.focus.isActive)
            }
            Button("Sample for 3 Seconds") { sample() }
                .disabled(!actions.contains("sample") || isSampling)
            Divider()
            Button("Reveal in Finder") { reveal() }
                .disabled((row.path ?? "").isEmpty)
            Button("Copy PID") { copyPids() }
        }
        if presentation == .activity {
            if !row.keys.isEmpty { Divider() }
            Button("Open Activity Monitor") { HogActions.openActivityMonitor() }
        }
    }

    /// Both quit items confirm first: through the owner's confirmation when
    /// one was given (it offers Quit and Force Quit), otherwise this row's.
    private func askToQuit(_ action: Action) {
        if let requestQuit {
            requestQuit(row)
        } else {
            pending = PendingAction(action: action, row: row)
        }
    }

    private func copyPids() {
        let pids = row.keys.map { String($0.pid) }.joined(separator: ", ")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(pids, forType: .string)
    }

    private func reveal() {
        guard let path = row.path, !path.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
    }

    /// Samples the first live member that is still the process the row was
    /// sampled from.  A member that changed or may not be sampled is reported
    /// through the store's error line, the same channel the other actions
    /// use, and nothing is sampled.
    private func sample() {
        store.lastError = nil
        store.lastNotice = nil
        switch ProcessControl.sampleChoice(members: row.keys, fallbackName: row.name) {
        case .ready(let key, let name):
            isSampling = true
            SampleReport.run(name: name, pid: key.pid) { outcome in
                isSampling = false
                switch outcome {
                case .written(let url):
                    if let showSample {
                        let tail = SampleReport.tailText(of: url)
                        showSample(ProcessSampleReport(
                            title: "Mac Process Sample",
                            detail: "A three-second sample of \(name).\u{00A0} The full report is saved in Logs/HogHunter as \(url.lastPathComponent).",
                            text: tail.isEmpty
                                ? "The report was written but could not be read back.\u{00A0} Open it from Logs/HogHunter."
                                : tail
                        ))
                    } else {
                        NSWorkspace.shared.open(url)
                    }
                case .failed(let message):
                    store.lastError = message
                }
            }
        case .blocked(let name, let reason):
            store.lastError = "\(name) is \(reason).\u{00A0} Hog Hunter will not sample it."
        case .changed(let name):
            store.lastError = "Nothing was sampled: \(name) changed since sampling."
        }
    }
}


/// Stored above the activity list so a refresh cannot dismiss a completed sample.
struct ProcessSampleReport: Identifiable {
    let id = UUID()
    var title: String
    var detail: String
    var text: String
}

struct ProcessSampleReportView: View {
    var report: ProcessSampleReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(report.title).font(.headline)
            Text(report.detail).foregroundStyle(.secondary)
            ScrollView {
                Text(report.text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 560, minHeight: 380)
    }
}
