import AppKit
import Foundation

/// Drives the iCloud Cleaner view (HH-251).  The scan runs off the main
/// thread and only when the owner turns the iCloud choice on; a test, the UI
/// smoke run and the screenshot run never read real iCloud unless they
/// inject a cleaner.
///
/// Every scan or removal is one operation with its own cancel flag and a
/// generation number.  Cancelling sets that operation's flag and moves the
/// generation on, so a later operation can never un-cancel an earlier one,
/// and an operation whose generation has moved on writes nothing back:  no
/// state, no count, no report, no follow-up scan.
@MainActor
final class ICloudCleanerStore: ObservableObject {
    enum State: Equatable {
        case idle
        case scanning
        case removing
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var report: ICloudDriveCleaner.Report?
    @Published var selectedIds: Set<String> = []
    @Published var showConfirmation = false
    /// Files checked so far in the running scan.
    @Published private(set) var checkedCount = 0
    @Published private(set) var lastSummary: String?

    private let cleaner: ICloudDriveCleaner?
    private var task: Task<Void, Never>?
    private var flag: ICloudCancelFlag?
    /// Moves on with every new or cancelled operation.
    private(set) var generation = 0

    /// `cleaner` nil means "the live one, when live probes are allowed".
    init(cleaner: ICloudDriveCleaner? = nil, runMode: ApplicationRunMode = .current) {
        if let cleaner {
            self.cleaner = cleaner
        } else {
            self.cleaner = runMode.allowsLiveProbes ? ICloudDriveCleaner() : nil
        }
    }

    var isBusy: Bool { state == .scanning || state == .removing }

    func scanIfIdle() {
        if case .idle = state { scan() }
    }

    /// Starts a new operation:  a fresh flag and the next generation.
    private func begin(_ newState: State) -> (flag: ICloudCancelFlag, generation: Int) {
        let fresh = ICloudCancelFlag()
        flag = fresh
        generation += 1
        state = newState
        return (fresh, generation)
    }

    private func isCurrent(_ operation: Int) -> Bool { operation == generation }

    func scan() {
        guard !isBusy, let cleaner else { return }
        checkedCount = 0
        let (flag, operation) = begin(.scanning)
        task = Task { [weak self] in
            // A scan stopped or superseded before it starts never runs.
            guard self?.isCurrent(operation) == true, !flag.isSet else { return }
            let report = await Task.detached(priority: .utility) {
                cleaner.scan(isCancelled: { flag.isSet }, progress: { count in
                    Task { @MainActor [weak self] in
                        guard let self, self.isCurrent(operation), self.state == .scanning else { return }
                        self.checkedCount = count
                    }
                })
            }.value
            guard let self, self.isCurrent(operation) else { return }
            self.report = report
            let valid = Set(report.findings.filter(\.canRemoveDownload).map(\.id))
            self.selectedIds = self.selectedIds.intersection(valid)
            self.state = .idle
        }
    }

    /// Stops the running scan or removal.  A scan ends at once.  A removal
    /// stops between files and stays `.removing` until the file in hand is
    /// done, so nothing can start beside it; then it reports what it removed
    /// and that it was stopped, and returns the state to idle itself.
    func cancel() {
        flag?.set()
        if state == .removing { return }
        flag = nil
        task?.cancel()
        task = nil
        generation += 1
        if isBusy { state = .idle }
    }

    func setReportForTest(_ report: ICloudDriveCleaner.Report?) {
        self.report = report
    }

    // MARK: - Selection

    func isSelected(_ finding: ICloudDriveCleaner.Finding) -> Bool { selectedIds.contains(finding.id) }

    func toggle(_ finding: ICloudDriveCleaner.Finding) {
        guard finding.canRemoveDownload else { return }
        if selectedIds.contains(finding.id) { selectedIds.remove(finding.id) } else { selectedIds.insert(finding.id) }
    }

    var selectedFindings: [ICloudDriveCleaner.Finding] {
        (report?.findings ?? []).filter { $0.canRemoveDownload && selectedIds.contains($0.id) }
    }

    var selectedBytes: UInt64 { selectedFindings.reduce(0) { $0 &+ $1.bytesOnMac } }

    // MARK: - Remove Download

    func removeSelectedDownloads() {
        guard !isBusy, let cleaner else { return }
        let chosen = selectedFindings
        guard !chosen.isEmpty else { return }
        let (flag, operation) = begin(.removing)
        task = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                cleaner.removeDownloads(chosen, isCancelled: { flag.isSet })
            }.value
            guard let self else { return }
            // The removed files are cloud-only now, whether or not this
            // removal was cancelled or superseded:  a download that is gone
            // stays gone.  Update the report in place rather than
            // rescanning, which also works when the view has gone away
            // while the removal ran.
            self.selectedIds.subtract(result.removedIds)
            if var report = self.report, !result.removedIds.isEmpty {
                report.findings = Self.afterRemoval(report.findings, removed: result.removedIds)
                self.report = report
            }
            // A cancelled or superseded removal writes nothing else, so it
            // cannot reset a newer operation's state or summary.
            guard self.isCurrent(operation) else { return }
            // A removal that ran to the end clears its choice.  One that was
            // stopped keeps the files it never reached selected, so Remove
            // picks up where it left off (Kody review on #430).
            if !result.stopped {
                self.selectedIds.subtract(chosen.map(\.id))
            }
            self.lastSummary = Self.summary(result)
            self.state = .idle
        }
    }

    /// Findings after their downloads were removed:  a downloaded copy has
    /// nothing left to offer and leaves the list; any other finding stays,
    /// cloud-only now.
    static func afterRemoval(_ findings: [ICloudDriveCleaner.Finding],
                             removed: Set<String>) -> [ICloudDriveCleaner.Finding] {
        findings.compactMap { finding in
            guard removed.contains(finding.id) else { return finding }
            if finding.kind == .downloadedCopy { return nil }
            var cloudOnly = finding
            cloudOnly.bytesOnMac = 0
            cloudOnly.canRemoveDownload = false
            return cloudOnly
        }
    }

    /// Stops a running scan and nothing else.  A confirmed removal keeps
    /// going when the view goes away, so its result is never silently lost
    /// (HH-251 review).
    func cancelScan() {
        if state == .scanning { cancel() }
    }

    static func summary(_ result: ICloudDriveCleaner.RemoveResult) -> String {
        var parts: [String] = []
        let noun = result.removed == 1 ? "download" : "downloads"
        parts.append("Removed \(result.removed) \(noun), freeing \(HogFormat.memory(result.bytesFreed)) on this Mac.")
        if result.skipped > 0 {
            parts.append("\(result.skipped) skipped because their iCloud state changed.")
        }
        if !result.errors.isEmpty {
            parts.append("\(result.errors.count) could not be removed.")
        }
        if result.stopped {
            parts.append("Stopped before every download was removed.")
        }
        return parts.joined(separator: "\u{00A0} ")
    }

    func reveal(_ finding: ICloudDriveCleaner.Finding) {
        NSWorkspace.shared.activateFileViewerSelecting([finding.url])
    }
}

/// A cancellation flag the detached work can read without hopping actors.
/// One per operation and never reset, so a new operation cannot un-cancel an
/// old one.
private final class ICloudCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
}
