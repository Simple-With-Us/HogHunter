import SwiftUI

/// The iCloud Cleaner (HH-250).  Shown in place of the cleaner's category
/// list while the iCloud choice beside the Standard / Extreme picker is on.
/// It removes downloaded copies (the files stay in iCloud) and lists junk
/// and large iCloud files for review; it deletes nothing from iCloud.
struct ICloudCleanerView: View {
    @ObservedObject var store: ICloudCleanerStore
    /// False in the UI harnesses, so they never start a scan.
    var autoScanOnAppear: Bool = true

    var body: some View {
        VStack(spacing: 10) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    intro
                    status
                    if let report = store.report {
                        ForEach(ICloudDriveCleaner.Kind.allCases, id: \.self) { kind in
                            let rows = report.findings(kind)
                            if !rows.isEmpty { group(kind, rows) }
                        }
                        if report.findings.isEmpty {
                            Text("Nothing to clean in iCloud Drive right now.")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.vertical, 12)
                        }
                    }
                }
            }
            bottomBar
        }
        .onAppear { if autoScanOnAppear { store.scanIfIdle() } }
        // Leaving stops a scan; a confirmed removal finishes and its result
        // waits here for the next visit.
        .onDisappear { store.cancelScan() }
        .confirmationDialog("Remove Downloads?", isPresented: $store.showConfirmation, titleVisibility: .visible) {
            Button("Remove \(store.selectedFindings.count) Download\(store.selectedFindings.count == 1 ? "" : "s")") {
                store.removeSelectedDownloads()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This frees \(HogFormat.memory(store.selectedBytes)) on this Mac.\u{00A0} The files stay in iCloud and download again when you open them.")
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("iCloud Drive")
                .font(.system(size: 13, weight: .semibold))
            Text("Removing a download keeps the file in iCloud.\u{00A0} Installers, large old files and possible copies are listed for review; delete them yourself in Finder if you no longer need them.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
    }

    @ViewBuilder
    private var status: some View {
        if store.state == .scanning {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text(store.checkedCount > 0
                     ? "Looking through iCloud Drive… \(store.checkedCount.formatted()) files checked"
                     : "Looking through iCloud Drive…")
                    .font(.system(size: 12))
                Spacer()
                Button("Stop") { store.cancel() }
                    .controlSize(.small)
            }
        } else if store.state == .removing {
            HStack(spacing: 8) {
                ProgressView().scaleEffect(0.7)
                Text("Removing downloads…").font(.system(size: 12))
            }
        } else if let report = store.report {
            VStack(alignment: .leading, spacing: 2) {
                if report.iCloudDriveMissing {
                    Text("iCloud Drive is not set up on this Mac.").font(.system(size: 12))
                } else {
                    Text("\(HogFormat.memory(report.downloadedBytes)) of downloads can be removed from this Mac.")
                        .font(.system(size: 12, weight: .medium))
                }
                if report.source == .spotlight {
                    Text("Found with Spotlight; files it has not indexed yet are not shown.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if report.isPartial {
                    Text("The scan stopped early; some files were not checked.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                }
                if let summary = store.lastSummary {
                    Text(summary).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func group(_ kind: ICloudDriveCleaner.Kind, _ rows: [ICloudDriveCleaner.Finding]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(kind.title).font(.system(size: 12, weight: .semibold))
                Spacer()
                Text("\(rows.count) • \(HogFormat.memory(rows.reduce(0) { $0 &+ $1.bytesInICloud })) in iCloud")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Text(kind.explanation)
                .font(.system(size: 11)).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(rows.prefix(100)) { row(for: $0) }
            if rows.count > 100 {
                Text("\(rows.count - 100) more not shown.").font(.system(size: 11)).foregroundStyle(.tertiary)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2), lineWidth: 1))
    }

    private func row(for finding: ICloudDriveCleaner.Finding) -> some View {
        HStack(spacing: 8) {
            if finding.canRemoveDownload {
                Toggle("", isOn: Binding(get: { store.isSelected(finding) }, set: { _ in store.toggle(finding) }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(store.isBusy)
                    .accessibilityLabel(store.isSelected(finding) ? "Deselect \(finding.title)" : "Select \(finding.title)")
            } else {
                Image(systemName: "icloud")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                    .help("Only in iCloud, so there is nothing to remove from this Mac.")
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(finding.title).font(.system(size: 12)).lineLimit(1).truncationMode(.middle)
                Text(finding.subtitle).font(.system(size: 10)).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 1) {
                Text(HogFormat.memory(finding.bytesInICloud)).font(.system(size: 11, weight: .medium))
                Text(finding.bytesOnMac > 0 ? "\(HogFormat.memory(finding.bytesOnMac)) on this Mac" : "Only in iCloud")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Button {
                store.reveal(finding)
            } label: {
                Image(systemName: "magnifyingglass")
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Reveal \(finding.title) in Finder")
        }
    }

    private var bottomBar: some View {
        HStack(spacing: 12) {
            Spacer()
            Button {
                store.scan()
            } label: {
                Label(store.report == nil ? "Scan" : "Rescan", systemImage: "arrow.clockwise")
                    .font(.system(size: 11))
            }
            .controlSize(.small)
            .disabled(store.isBusy)

            Button {
                store.showConfirmation = true
            } label: {
                Text("Remove Downloads").font(.system(size: 12, weight: .semibold)).padding(.horizontal, 4)
            }
            .buttonStyle(.borderedProminent)
            .disabled(store.selectedFindings.isEmpty || store.isBusy)
        }
        .padding(.top, 4)
    }
}

/// The iCloud choice beside the Standard / Extreme picker.  It is a separate
/// kind of choice, so it sits apart from the picker (`gapFromTierPicker`)
/// rather than joined to it (owner, December 2).
struct ICloudCleanerToggle: View {
    @Binding var isOn: Bool
    var isDisabled: Bool = false

    static let gapFromTierPicker: CGFloat = 28

    var body: some View {
        Toggle(isOn: $isOn) {
            Label("iCloud", systemImage: "icloud")
                .font(.system(size: 11, weight: .medium))
        }
        .toggleStyle(.button)
        .fixedSize()
        .disabled(isDisabled)
        .help("iCloud Cleaner: remove downloaded copies that stay in iCloud, and review large iCloud files.")
        .accessibilityLabel("iCloud Cleaner")
    }
}

extension CleanTier {
    /// The badge beside the cleaner controls, with the iCloud choice on or off.
    static func badge(tier: CleanTier, iCloud: Bool) -> String {
        iCloud ? "Stays in iCloud" : tier.badge
    }
}
