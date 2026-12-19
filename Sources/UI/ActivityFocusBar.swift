import AppKit
import SwiftUI

/// The Focus strip above the process list.
///
/// It is the session's one home in the interface:  while a Prioritize
/// session runs it names the target, the strength, the processes that
/// were lowered and when the session ends, with the Stop Prioritizing
/// control beside them.  When a reminder comes due the strip becomes
/// the reminder — it asks, and it changes nothing itself; only the
/// owner's answer does.  After a session ends, the strip keeps the
/// report — including any change that could not be put back, in plain
/// words — until the owner dismisses it.
///
/// With no session and no report the strip is not there at all —
/// unless Prioritize cannot start on this Mac at all, in which case
/// the strip carries that standing fact and its reason, so the
/// feature's absence is explained where it would have appeared
/// rather than discovered at click time.
struct ActivityFocusBar: View {
    @ObservedObject var store: HogStore
    @ObservedObject var session: ActivityFocusSession

    var body: some View {
        if session.reminderPending, let active = session.active {
            reminderCard(active)
        } else if let active = session.active {
            sessionCard(active)
        } else if !reportLines.isEmpty || session.endNote != nil || store.focusLaunchNote != nil {
            reportCard
        } else if case .unavailable(let reason) = store.focusStartAvailability {
            unavailableCard(reason)
        }
    }

    /// The standing explanation, shown while no session runs:  the
    /// backend's own refusal, in its own words.  It is one line,
    /// not a card — the panel's height is fixed and the process
    /// list below has a floor the layout tests enforce, so the
    /// standing state takes a single line of the strip and the
    /// reason is middle-truncated where the panel is narrow:  its
    /// operative end ("could not be put back exactly") stays
    /// visible, and the row menu carries the full text.  The
    /// negative vertical padding is deliberate:  the panel's
    /// height budget predates a standing state in this strip, so
    /// the line borrows the section gaps around the strip rather
    /// than the lists' floor.
    private func unavailableCard(_ reason: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: "bolt.slash")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Text("Prioritize unavailable on this Mac: \(reason)")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.vertical, -4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Prioritize unavailable on this Mac: \(reason)")
    }

    private func sessionCard(_ active: ActivityFocusSession.Active) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Prioritizing \(active.targetName)")
                    .font(.system(size: 12, weight: .semibold))
                Text(active.strength == .mild ? "Mild" : "Moderate")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Stop Prioritizing") { store.endPriority() }
                    .controlSize(.small)
            }
            Text("\(active.targetName) itself was not changed.\u{00A0} \(loweredText(active))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Text(endText(active))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Prioritizing \(active.targetName)")
    }

    private func reminderCard(_ active: ActivityFocusSession.Active) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Still Prioritizing \(active.targetName)?")
                .font(.system(size: 12, weight: .semibold))
            Text("Prioritize is still running for \(active.targetName).\u{00A0} \(loweredText(active))")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Keep Prioritizing") { session.keepPrioritizing() }
                    .controlSize(.small)
                Button("Stop Prioritizing") { store.endPriority() }
                    .controlSize(.small)
                Spacer()
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.orange, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Still prioritizing \(active.targetName)?")
    }

    /// The last session's outcomes, rendered line by line.
    private var reportLines: [String] {
        session.lastOutcomes.map(HogStore.focusLine(for:))
    }

    private var reportCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Prioritize Report")
                    .font(.system(size: 12, weight: .semibold))
                Spacer()
                Button("Dismiss") {
                    store.clearFocusReport()
                }
                .controlSize(.small)
            }
            if let note = store.focusLaunchNote ?? session.endNote {
                Text(note)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(reportLines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
        )
    }

    /// The processes the session lowered, named, with what was done to
    /// each.
    private func loweredText(_ active: ActivityFocusSession.Active) -> String {
        let parts = active.affected.map { "\($0.name) (\($0.summary.lowercasedFirst))" }
        return "Lowered: \(parts.joined(separator: ", "))."
    }

    /// When the session ends:  its time limit, or the owner's stop.
    private func endText(_ active: ActivityFocusSession.Active) -> String {
        if let expiresAt = active.expiresAt {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            formatter.dateStyle = .none
            return "Ends at \(formatter.string(from: expiresAt)) and puts every change back."
        }
        return "No time limit.\u{00A0} It runs until you stop it."
    }
}

private extension String {
    /// The summary with its first letter lowered, for mid-sentence use.
    var lowercasedFirst: String {
        guard let first else { return self }
        return first.lowercased() + dropFirst()
    }
}
