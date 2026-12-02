import AppKit
import Combine
import Foundation
import SwiftUI

/// Observable store managing state, scan execution, selection, and safe cleaning
/// for Hog Hunter's disk cleaner.
@MainActor
final class DiskCleanerStore: ObservableObject {
    enum State: Equatable {
        case idle
        case scanning(category: String)
        case scanned(CleanScanReport)
        case cleaning(progress: Double, currentItem: String)
        case cleaned(CleanResult)
        case failed(String)

        static func == (lhs: State, rhs: State) -> Bool {
            switch (lhs, rhs) {
            case (.idle, .idle): return true
            case (.scanning(let a), .scanning(let b)): return a == b
            case (.scanned(let a), .scanned(let b)): return a.scannedAt == b.scannedAt
            case (.cleaning(let p1, let c1), .cleaning(let p2, let c2)): return p1 == p2 && c1 == c2
            case (.cleaned(let a), .cleaned(let b)): return a.cleanedAt == b.cleanedAt
            case (.failed(let a), .failed(let b)): return a == b
            default: return false
            }
        }
    }

    @Published private(set) var state: State = .idle
    @Published var selectedItemIds: Set<String> = []
    @Published var expandedCategoryIds: Set<String> = []
    @Published private(set) var report: CleanScanReport?
    @Published var showConfirmation: Bool = false
    @Published var selectedTier: CleanTier = .standard
    @Published var acknowledgedExtremeDisclaimer: Bool = false
    /// The iCloud Cleaner choice beside the tier picker (HH-250).  While it
    /// is on, the cleaner view shows the iCloud Cleaner instead of the
    /// category list; the tier and its scan are untouched.
    @Published var showsICloud: Bool = false
    @Published var exclusions: CleanerExclusions
    /// Where exclusions live.  Tests pass a throwaway suite.
    private let exclusionsDefaults: UserDefaults
    /// Dashboard option edits require an explicit Scan.  The standalone
    /// Storage window keeps its existing automatic rescan behavior.
    private let rescanAfterExclusionChange: Bool
    /// The dashboard's Storage tab requires an explicit Scan, so changing a
    /// tier or an exclusion updates the stored options without starting a walk.
    private let manualScanOnly: Bool
    /// Set when an exclusion edit arrives while a clean is in flight, so the
    /// report it was scanned under is dropped as soon as that clean finishes.
    private var reportIsStale = false
    @Published private(set) var tempFilePolicy: TempFileSafetyPolicy
    private var tempPolicyObserver: AnyCancellable?
    private var tempPolicyRevision = TempFileSafetyPolicy.currentRevision

    /// Invalidate hidden dashboard stores too; changing safety never starts a scan.
    func reloadTempFilePolicy() {
        let policy = TempFileSafetyPolicy.load(from: exclusionsDefaults)
        let revision = TempFileSafetyPolicy.currentRevision
        guard policy != tempFilePolicy || revision != tempPolicyRevision else { return }
        tempFilePolicy = policy
        tempPolicyRevision = revision
        if isCleaning {
            // Keep the active report/progress stable and discard its stale
            // results after the existing clean finishes.
            reportIsStale = true
            showConfirmation = false
        } else if case .cleaned = state {
            // The notification is deferred to the main run loop, so a policy
            // edit saved as a clean finishes can land after it.  The report is
            // still stale, but the clean's result must stay on screen.
            reportIsStale = false
            report = nil
            selectedItemIds.removeAll()
            expandedCategoryIds.removeAll()
            showConfirmation = false
        } else {
            discardResults()
        }
    }

    func setTempFileMinimumUntouchedHours(_ hours: Double) {
        TempFileSafetyPolicy.save(hours: hours, to: exclusionsDefaults)
        reloadTempFilePolicy()
    }


    var isCleaning: Bool {
        if case .cleaning = state { return true }
        return false
    }

    var isBusy: Bool {
        switch state {
        case .scanning, .cleaning: return true
        default: return false
        }
    }

    /// Re-reads the stored exclusions.  The phone and the Settings window edit
    /// the same value, so a copy loaded at launch goes stale.
    func reloadExclusions() {
        let updated = CleanerExclusions.load(from: exclusionsDefaults)
        // A clean in flight is already running against the items the report
        // held, so dropping it here would blank the page mid-clean.  Remember
        // it instead: `exclusions` is about to equal `updated`, so without the
        // flag this edit could never invalidate the report again.
        if updated != exclusions && manualScanOnly {
            if isCleaning { reportIsStale = true } else { discardResults() }
        }
        exclusions = updated
    }

    func toggleCategoryExclusion(_ category: CleanCategory) {
        exclusions = CleanerExclusions.update(in: exclusionsDefaults) { $0.toggleCategory(category) }
        rescanAfterOptionChange()
    }

    func addExcludedPath(_ path: String) {
        let normalized = (path as NSString).standardizingPath
        guard !normalized.isEmpty else { return }
        exclusions = CleanerExclusions.update(in: exclusionsDefaults) { current in
            if !current.excludedPaths.contains(normalized) { current.excludedPaths.append(normalized) }
        }
        rescanAfterOptionChange()
    }

    func removeExcludedPath(_ path: String) {
        exclusions = CleanerExclusions.update(in: exclusionsDefaults) { $0.removePath(path) }
        rescanAfterOptionChange()
    }

    /// An exclusion edit invalidates the results on screen.  Manual-scan mode
    /// drops them and waits for Scan; otherwise a scan follows the edit.
    private func rescanAfterOptionChange() {
        if manualScanOnly {
            // A clean in flight is already running against the items the report
            // held, so dropping it here would blank the page mid-clean.
            if !isCleaning { discardResults() }
        }
        else if rescanAfterExclusionChange { scan() }
    }

    /// Drops results that no longer describe the stored options, so nothing is
    /// shown or cleaned under a tier or an exclusion set the scan never saw.
    private func discardResults() {
        cancelScan()
        reportIsStale = false
        report = nil
        selectedItemIds.removeAll()
        expandedCategoryIds.removeAll()
        showConfirmation = false
        if !isCleaning { state = .idle }
    }

    /// Tests publish provisional reports without scanning a real filesystem.
    typealias ScanOperation = (CleanTier, CleanerExclusions, DiskCleaner.ScanDepth,
                              @escaping (CleanScanReport) -> Void, @escaping (String) -> Void) async -> CleanScanReport
    private let scanOperation: ScanOperation
    let cleaner: DiskCleaner
    /// Append-only cleanup history under the stable app-support namespace.
    /// Refreshed on clean and on view appear so the hero header's "last cleanup" line is always fresh.
    let historyStore: CleanupHistoryStore
    @Published private(set) var lastCleanup: CleanupHistoryRecord?
    private var isScanInFlight = false
    private var scanTask: Task<Void, Never>?
    private var cleanTask: Task<Void, Never>?
    private var currentScanId: UUID?
    private var currentCleanId: UUID?

    init(cleaner: DiskCleaner = DiskCleaner(),
         historyStore: CleanupHistoryStore = CleanupHistoryStore(inMemory: false),
         exclusionsDefaults: UserDefaults = CleanerExclusions.sharedDefaults,
         rescanAfterExclusionChange: Bool = true,
         manualScanOnly: Bool = false,
         scanOperation: ScanOperation? = nil) {
        self.cleaner = cleaner
        self.scanOperation = scanOperation ?? { tier, exclusions, depth, partial, progress in
            await cleaner.scan(tier: tier, exclusions: exclusions, depth: depth,
                               partialReport: partial, progress: progress)
        }
        self.historyStore = historyStore
        self.exclusionsDefaults = exclusionsDefaults
        self.rescanAfterExclusionChange = rescanAfterExclusionChange
        self.manualScanOnly = manualScanOnly
        self.exclusions = CleanerExclusions.load(from: exclusionsDefaults)
        self.tempFilePolicy = TempFileSafetyPolicy.load(from: exclusionsDefaults)
        self.lastCleanup = historyStore.latestRecord()
        tempPolicyObserver = NotificationCenter.default.publisher(for: .tempFileSafetyPolicyChanged)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.reloadTempFilePolicy() }
    }

    deinit {
        scanTask?.cancel()
        cleanTask?.cancel()
    }

    // MARK: - Scan

    /// Switches the active cleaning tier and initiates a scan for that tier.
    /// In manual-scan mode the tier is recorded and the stale results dropped,
    /// so the walk only ever starts from the Scan button.
    func setTier(_ tier: CleanTier) {
        guard tier != selectedTier else { return }
        selectedTier = tier
        // A tier switch voids any Extreme acknowledgement: returning to
        // Extreme must ask again, so a stale ack cannot authorise a later
        // destructive scan/clean it was never shown for.
        acknowledgedExtremeDisclaimer = false
        if manualScanOnly { discardResults() } else { scan() }
    }

    /// Cancels any in-flight clutter scan.
    func cancelScan() {
        // Provisional results never become cleanable by cancelling or leaving the view.
        if isScanInFlight {
            report = nil
            selectedItemIds.removeAll()
            expandedCategoryIds.removeAll()
            showConfirmation = false
        }
        currentScanId = nil
        scanTask?.cancel()
        scanTask = nil
        isScanInFlight = false
        if case .scanning = state {
            state = .idle
        }
    }

    /// Cancels all background cleaner tasks (scan or deletion).
    func cancelAll() {
        cancelScan()
        currentCleanId = nil
        cleanTask?.cancel()
        cleanTask = nil
        if case .cleaning = state {
            state = .idle
        }
    }

    /// Initiates a full disk clutter scan for the active tier.
    #if DEBUG
    /// Test seam: a scan report without a disk scan, so a layout test can draw
    /// the category list.  Release builds contain no entry point.
    func setReportForTest(_ report: CleanScanReport?) {
        self.report = report
    }
    #endif

    func scan(depth: DiskCleaner.ScanDepth = .quick) {
        guard ApplicationRunMode.current != .uiHarness else { return }
        cancelScan()
        reloadExclusions()
        reloadTempFilePolicy()
        report = nil
        selectedItemIds.removeAll()
        isScanInFlight = true
        let scanId = UUID()
        currentScanId = scanId
        let currentTier = selectedTier
        state = .scanning(category: "Starting \(currentTier.title) scan…")

        let activeExclusions = exclusions
        let scanOperation = self.scanOperation
        scanTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }

            let scanReport = await scanOperation(currentTier, activeExclusions, depth, { partial in
                    Task { @MainActor [weak self] in
                        guard let self, self.currentScanId == scanId, self.isScanInFlight,
                              (self.report?.categories.count ?? 0) <= partial.categories.count else { return }
                        self.report = partial
                        // Suggestions are visible during scanning, but only a finalized report
                        // supplies default selections or cleaning authority.
                    }
                }, { categoryTitle in
                Task { @MainActor [weak self] in
                    guard let self, self.currentScanId == scanId else { return }
                    self.state = .scanning(category: categoryTitle)
                }
            })

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.currentScanId == scanId else { return }
                self.report = scanReport
                // A fresh scan supersedes any report an edit marked stale.
                self.reportIsStale = false

                // Initialize selections according to category defaultSelected and item isSelected
                var initialSelected: Set<String> = []
                for catReport in scanReport.categories where catReport.category.defaultSelected {
                    for item in catReport.items where item.isSelected {
                        initialSelected.insert(item.id)
                    }
                }
                self.selectedItemIds = initialSelected
                self.state = .scanned(scanReport)
                self.isScanInFlight = false
                self.scanTask = nil
                self.currentScanId = nil
            }
        }
    }

    // MARK: - Selections

    func isItemSelected(_ item: CleanItem) -> Bool {
        selectedItemIds.contains(item.id)
    }

    func toggleItemSelection(_ item: CleanItem) {
        if selectedItemIds.contains(item.id) {
            selectedItemIds.remove(item.id)
        } else {
            selectedItemIds.insert(item.id)
        }
    }

    func isCategoryFullySelected(_ category: CleanCategory) -> Bool {
        guard let items = items(for: category), !items.isEmpty else { return false }
        return items.allSatisfy { selectedItemIds.contains($0.id) }
    }

    func isCategoryPartiallySelected(_ category: CleanCategory) -> Bool {
        guard let items = items(for: category), !items.isEmpty else { return false }
        let selectedCount = items.filter { selectedItemIds.contains($0.id) }.count
        return selectedCount > 0 && selectedCount < items.count
    }

    func toggleCategorySelection(_ category: CleanCategory) {
        guard let items = items(for: category) else { return }
        if isCategoryFullySelected(category) {
            for item in items {
                selectedItemIds.remove(item.id)
            }
        } else {
            for item in items {
                selectedItemIds.insert(item.id)
            }
        }
    }

    func selectAll() {
        guard let report else { return }
        for cat in report.categories {
            for item in cat.items {
                selectedItemIds.insert(item.id)
            }
        }
    }

    func deselectAll() {
        selectedItemIds.removeAll()
    }

    func toggleCategoryExpanded(_ category: CleanCategory) {
        if expandedCategoryIds.contains(category.id) {
            expandedCategoryIds.remove(category.id)
        } else {
            expandedCategoryIds.insert(category.id)
        }
    }

    func isCategoryExpanded(_ category: CleanCategory) -> Bool {
        expandedCategoryIds.contains(category.id)
    }

    // MARK: - Metrics

    func items(for category: CleanCategory) -> [CleanItem]? {
        report?.categories.first(where: { $0.category == category })?.items
    }

    func categorySelectedBytes(_ category: CleanCategory) -> UInt64 {
        guard let items = items(for: category) else { return 0 }
        return items.filter { selectedItemIds.contains($0.id) }.reduce(0 as UInt64) { $0 &+ $1.bytes }
    }

    /// Selection totals from one pass over the report, cached on
    /// (scan, selection).  The hero, bottom bar and confirmation each
    /// asked for these per render, so one checkbox toggle cost five
    /// full scans over thousands of items.
    private var totalsCache: (scannedAt: Date, ids: Set<String>, total: UInt64, internalBytes: UInt64, externalBytes: UInt64, approximate: Bool)?

    private func selectionTotals() -> (total: UInt64, internalBytes: UInt64, externalBytes: UInt64, approximate: Bool) {
        guard let report else { return (0, 0, 0, false) }
        if let cache = totalsCache, cache.scannedAt == report.scannedAt, cache.ids == selectedItemIds {
            return (cache.total, cache.internalBytes, cache.externalBytes, cache.approximate)
        }
        var total: UInt64 = 0
        var internalBytes: UInt64 = 0
        var externalBytes: UInt64 = 0
        var approximate = false
        for cat in report.categories {
            for item in cat.items where selectedItemIds.contains(item.id) {
                total &+= item.bytes
                if item.isExternal { externalBytes &+= item.bytes } else { internalBytes &+= item.bytes }
                if item.isApproximate { approximate = true }
            }
        }
        totalsCache = (report.scannedAt, selectedItemIds, total, internalBytes, externalBytes, approximate)
        return (total, internalBytes, externalBytes, approximate)
    }

    func totalSelectedBytes() -> UInt64 { selectionTotals().total }

    func totalSelectedInternalBytes() -> UInt64 { selectionTotals().internalBytes }

    func totalSelectedExternalBytes() -> UInt64 { selectionTotals().externalBytes }

    func totalSelectedItemsCount() -> Int {
        selectedItemIds.count
    }

    /// True when the selection holds an iCloud file whose clean removes only
    /// the download (HH-250), so the confirmation can say so.
    func selectionIncludesICloudDownloads() -> Bool {
        guard let report else { return false }
        return report.categories.contains { category in
            category.items.contains { $0.keepsInCloud && selectedItemIds.contains($0.id) }
        }
    }

    static let iCloudConfirmationNote = "iCloud files keep their iCloud copy; only their download is removed from this Mac."

    /// True when any selected item's size walk hit its file cap, so the
    /// selected total is a lower bound, not an exact size.
    func selectionIsApproximate() -> Bool { selectionTotals().approximate }

    func totalDiscoveredBytes() -> UInt64 {
        report?.totalBytes ?? 0
    }

    // MARK: - Cleaning

    /// Executes cleaning on all selected items with APFS snapshot preservation.
    func cleanSelected(createSnapshot: Bool = true) {
        guard !isCleaning, !isScanInFlight else { return }
        // A policy edit since the scan voids its temp rows.  Note the mismatch
        // before the reload discards the report, so a clean that cannot run
        // says why instead of silently emptying the panel.
        let policyChanged = TempFileSafetyPolicy.load(from: exclusionsDefaults) != tempFilePolicy
            || TempFileSafetyPolicy.currentRevision != tempPolicyRevision
        // Both external exclusion edits and temp-policy changes invalidate
        // stale results before any selected items are captured.
        reloadExclusions()
        reloadTempFilePolicy()
        guard let report else {
            if policyChanged && !isCleaning {
                state = .failed("Temp file safety policy changed.\u{00A0} Scan again to clean with the new setting.")
            }
            return
        }

        let itemsToClean = report.categories.flatMap { $0.items }.filter { selectedItemIds.contains($0.id) }
        guard !itemsToClean.isEmpty else { return }

        cleanTask?.cancel()
        cleanTask = nil
        let cleanId = UUID()
        currentCleanId = cleanId

        let currentTier = selectedTier
        // `clean` re-filters against the stored value, not the launch-time copy.
        let activeExclusions = exclusions
        let totalItems = max(1, itemsToClean.count)
        state = .cleaning(progress: 0, currentItem: "Preparing…")
        let initialProgress = CompanionCleanProgress(
            isCleaning: true,
            phase: "preparing",
            progress: 0.0,
            statusText: "Preparing…",
            currentItem: nil,
            itemsCleaned: 0,
            totalItems: totalItems,
            bytesReclaimed: 0,
            formattedBytesReclaimed: "0 B",
            snapshotName: nil,
            error: nil
        )
        let initialUpdate = DiskCleanerProgressUpdate(runId: cleanId, progress: initialProgress)
        NotificationCenter.default.post(name: .diskCleanerProgressChanged, object: initialUpdate)

        cleanTask = Task.detached(priority: .userInitiated) { [weak self, cleaner] in
            guard let self else { return }

            var lastReportedTime = Date.distantPast
            var lastReportedProgress: Double = -1.0
            let result = await cleaner.clean(items: itemsToClean, tier: currentTier, createSnapshot: createSnapshot, exclusions: activeExclusions) { progress, currentItem in
                let now = Date()
                let isSpecial = DiskCleaner.isSnapshotProgress(currentItem) || progress >= 1.0 || (progress - lastReportedProgress) >= 0.02 || now.timeIntervalSince(lastReportedTime) >= 0.1
                if isSpecial {
                    lastReportedProgress = progress
                    lastReportedTime = now
                    Task { @MainActor [weak self] in
                        guard let self, self.currentCleanId == cleanId else { return }
                        self.state = .cleaning(progress: progress, currentItem: currentItem)
                        let activeProg = CompanionCleanProgress(
                            isCleaning: true,
                            phase: DiskCleaner.isSnapshotProgress(currentItem) ? "snapshot" : (progress >= 1.0 ? "finishing" : "cleaning"),
                            progress: progress,
                            statusText: DiskCleaner.isSnapshotProgress(currentItem) ? currentItem : "Cleaning \(currentItem)…",
                            currentItem: currentItem,
                            itemsCleaned: Int(progress * Double(totalItems)),
                            totalItems: totalItems,
                            bytesReclaimed: 0,
                            formattedBytesReclaimed: "…",
                            snapshotName: nil,
                            error: nil
                        )
                        let activeUpdate = DiskCleanerProgressUpdate(runId: cleanId, progress: activeProg)
                        NotificationCenter.default.post(name: .diskCleanerProgressChanged, object: activeUpdate)
                    }
                }
            }

            guard !Task.isCancelled else { return }

            await MainActor.run {
                guard self.currentCleanId == cleanId else { return }
                // An exclusion or temp-policy edit mid-clean left this report
                // describing paths the scan never saw.  Drop it now that the
                // deletion is done; `state` is still `.cleaning`, so the result
                // banner below survives.
                if self.reportIsStale {
                    self.discardResults()
                }
                self.selectedItemIds.removeAll()
                self.state = .cleaned(result)
                self.cleanTask = nil
                self.currentCleanId = nil
                let completedProg = CompanionCleanProgress(
                    isCleaning: false,
                    phase: "completed",
                    progress: 1.0,
                    statusText: "Clean complete: \(result.formattedBytesReclaimed) moved or removed (estimated)",
                    currentItem: nil,
                    itemsCleaned: result.itemsRemoved,
                    totalItems: totalItems,
                    bytesReclaimed: result.bytesReclaimed,
                    formattedBytesReclaimed: result.formattedBytesReclaimed,
                    snapshotName: result.snapshotName,
                    error: result.errors.isEmpty ? nil : "\(result.errors.count) items could not be removed.\u{00A0} Details are on the Mac.",
                    observedFreeBytesChange: result.observedFreeBytesChange
                )
                let completedUpdate = DiskCleanerProgressUpdate(runId: cleanId, progress: completedProg)
                NotificationCenter.default.post(name: .diskCleanerProgressChanged, object: completedUpdate)

                // Persist only after the user is happy: a failed clean (no
                // items removed) gets no row.  The record is built in one place,
                // shared with a clean the phone starts.
                if let record = CleanupHistoryRecord.record(from: result) {
                    self.historyStore.append(record)
                    self.lastCleanup = record
                }
            }
        }
    }

    // MARK: - Finder Integration

    func revealInFinder(url: URL) {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Cleanup History

    /// Re-reads the latest cleanup history record from disk.  Called by the view
    /// on appear so a record written by an earlier launch (or an external
    /// `cleanup-history.jsonl` edit) is visible without restarting the panel.
    func refreshLastCleanup() {
        lastCleanup = historyStore.latestRecord()
    }
}
