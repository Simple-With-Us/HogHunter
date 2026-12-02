import AppKit
import Foundation

/// Drives the iCloud Cleaner view (HH-250).  The scan runs off the main
/// thread and only when the owner turns the iCloud choice on; a test, the UI
/// smoke run and the screenshot run never read real iCloud unless they
/// inject a cleaner.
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

    private let cleaner: ICloudDriveCleaner?
    private var task: Task<Void, Never>?
    private let cancelFlag = ICloudCancelFlag()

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

    func scan() {
        guard !isBusy, let cleaner else { return }
        state = .scanning
        checkedCount = 0
        cancelFlag.reset()
        let flag = cancelFlag
        task = Task { [weak self] in
            let report = await Task.detached(priority: .utility) {
                cleaner.scan(isCancelled: { flag.isSet }, progress: { count in
                    Task { @MainActor [weak self] in
                        if self?.state == .scanning { self?.checkedCount = count }
                    }
                })
            }.value
            guard let self, !Task.isCancelled else { return }
            self.report = report
            let valid = Set(report.findings.filter(\.canRemoveDownload).map(\.id))
            self.selectedIds = self.selectedIds.intersection(valid)
            self.state = .idle
        }
    }

    func cancel() {
        cancelFlag.set()
        task?.cancel()
        task = nil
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
        state = .removing
        cancelFlag.reset()
        let flag = cancelFlag
        task = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                cleaner.removeDownloads(chosen, isCancelled: { flag.isSet })
            }.value
            guard let self else { return }
            self.selectedIds.subtract(chosen.map(\.id))
            self.lastSummary = Self.summary(result)
            self.state = .idle
            // The removed files are cloud-only now; a fresh scan shows that.
            self.scan()
        }
    }

    @Published private(set) var lastSummary: String?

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
        return parts.joined(separator: "\u{00A0} ")
    }

    func reveal(_ finding: ICloudDriveCleaner.Finding) {
        NSWorkspace.shared.activateFileViewerSelecting([finding.url])
    }
}

/// A cancellation flag the detached scan can read without hopping actors.
private final class ICloudCancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set() { lock.lock(); value = true; lock.unlock() }
    func reset() { lock.lock(); value = false; lock.unlock() }
}
