import AppKit
import SwiftUI

/// The remote server's headline, on the main window.
///
/// Owner 2026-10-19: the server readings used to live inside the Maintain
/// tab, where the card buried the maintenance content the tab exists for and
/// the readings themselves sat below the fold, so nobody knew they were
/// there.  The strip puts the answer on the Activity tab, where it is always
/// on screen, and the Server tab holds the full card.
///
/// The strip is one line: the host, then CPU, memory and disk.  The CPU
/// number is the live five-second reading while it is fresh, else the
/// snapshot's, so the strip ticks on the same beat as the panel (Jay,
/// 2026-11-20).  Value digits read in the primary color: Jay the same day
/// asked for black numbers because the yellow severity text was too hard to
/// read.  It appears only when a host is configured: with no server there is
/// nothing to say, and the Server tab explains how to set one up.
struct VPSStatusStripView: View {
    @ObservedObject var store: VPSStatusStore
    /// Opens the Server tab.
    var onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 8) {
                Image(systemName: "server.rack")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.accentColor)

                if let snapshot = store.snapshot {
                    Text(snapshot.host)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    headline(snapshot)
                } else if store.isLoading {
                    ProgressView().controlSize(.small)
                    Text(HHReadingText.reading)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                } else if let error = store.errorMessage, !error.isEmpty {
                    ContrastChip(text: "Server Unreadable", tone: .caution, size: 10)
                        .fixedSize()
                        .help(error)
                } else {
                    // Not reading and nothing to show: a different state from
                    // the reading one, so the strip never looks like it is
                    // working when it is not.
                    Text(HHReadingText.none)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 6)

                trailingTime

                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color(nsColor: .separatorColor).opacity(0.4), lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .help("Remote server status.\u{00A0} Click for the full report.")
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityHint("Opens the server tab")
    }

    /// The snapshot's age, marked stale while refresh is failing so an old
    /// reading never presents as live.  Its own view, not an inline
    /// conditional in the body: the strip's body is already at the edge of
    /// what the compiler will type-check in reasonable time.
    @ViewBuilder
    private var trailingTime: some View {
        if let snapshot = store.snapshot {
            if store.isStale {
                HStack(spacing: 5) {
                    HHStaleChip(help: staleReason, size: 9)
                    Text(snapshot.relativeTimeString())
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
                .help(staleReason)
                .accessibilityValue(staleReason)
            } else {
                Text(snapshot.relativeTimeString())
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Why the on-screen reading is stale, for the tooltip and screen
    /// readers.  The body stays generic: a refresh failure is raw SSH text
    /// and can name host internals, so only its first line travels here.
    private var staleReason: String {
        if let line = store.errorMessage?.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            return "Refresh failed.\u{00A0} \(line)"
        }
        return "Refresh overdue.\u{00A0} Showing the last successful reading."
    }

    /// What a screen reader says.  The numbers are in the label, not only in
    /// the drawing: the whole point of the strip is that the server's state is
    /// readable without looking closely at a row of percentages.  The
    /// reading's age and staleness are in it too: the strip's label replaces
    /// the child views' own text, so anything the marker shows visually has
    /// to be said here or a screen reader never hears it.
    private var accessibilityLabel: String {
        Self.stripLabel(snapshot: store.snapshot, isStale: store.isStale,
                        cpuTextOverride: store.displayCpuWithSource.cpu.map { String(format: "%.0f%%", $0.pct) })
    }

    /// The strip's spoken label, so it can be pinned by a test: the host,
    /// then each reading, then how old the reading is and whether it is
    /// stale.  `cpuTextOverride` says the CPU the strip actually shows — the
    /// live reading while it is fresh — so a screen reader speaks the same
    /// number a sighted reader sees.
    static func stripLabel(snapshot: VPSStatusSnapshot?, isStale: Bool = false, cpuTextOverride: String? = nil) -> String {
        guard let snapshot, let headline = snapshot.headline else {
            return "Remote server status"
        }
        var parts = ["Server \(headline.host)"]
        if let cpu = cpuTextOverride ?? headline.cpuText { parts.append("CPU \(cpu)") }
        if let memory = headline.memoryText { parts.append("RAM \(memory)") }
        if let disk = headline.diskText { parts.append("disk \(disk)") }
        if let extra = headline.extraDiskText { parts.append("fleet-extra \(extra)") }
        parts.append("read \(snapshot.relativeTimeString())")
        if isStale { parts.append("stale") }
        return parts.joined(separator: ", ")
    }

    /// CPU, memory and disk, in plain black digits (Jay, 2026-11-20).
    @ViewBuilder
    private func headline(_ snapshot: VPSStatusSnapshot) -> some View {
        if let headline = snapshot.headline {
            HStack(spacing: 10) {
                metric("CPU", store.displayCpuWithSource.cpu.map { String(format: "%.0f%%", $0.pct) } ?? headline.cpuText)
                metric("Memory", headline.memoryText)
                metric("Disk", headline.diskText)
                if let extra = headline.extraDiskText {
                    metric("Extra", extra)
                }
            }
        }
    }

    private func metric(_ label: String, _ value: String?) -> some View {
        HStack(spacing: 3) {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
            Text(value ?? "—")
                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }
}

/// The Server tab: the full card, with a line saying what it is.
///
/// The remote host is a peer machine, not a part of the maintenance: owner
/// 2026-10-19, "the server is just another computer/operational platform like
/// another mac would be".  So its readings live here, in their own tab, and
/// the Maintain tab carries no server figures at all.
struct ServerStatusView: View {
    @ObservedObject var store: VPSStatusStore
    /// Which part of the server snapshot this view shows, so each section of
    /// the server scope answers with its own readings.
    var section: VPSResourceSection = .all
    /// The store's shared controls, forwarded to the card.  Nil keeps the
    /// card's own instances, for callers outside the panel.
    var control: ServerControl? = nil
    var maintenance: ServerMaintenanceControl? = nil
    /// The CPU Scale setting, forwarded to the card.
    var cpuScale: CpuScale = .perCore

    var body: some View {
        // No "Remote Server" line: the page title names the host scope, and
        // a second and third stacked title only pushed the readings down
        // (HH-252).
        VStack(alignment: .leading, spacing: 8) {
            VPSResourceCardView(store: store, section: section, control: control, maintenance: maintenance,
                                cpuScale: cpuScale)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
    }
}
