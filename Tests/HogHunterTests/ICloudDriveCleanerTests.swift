import XCTest
@testable import HogHunter

/// HH-250:  the iCloud Cleaner.  Files are real (empty) files in a temporary
/// home so the folder walk is real; every iCloud fact and every eviction is
/// injected, so no test reads or changes a real iCloud file.
final class ICloudDriveCleanerTests: XCTestCase {
    typealias Facts = ICloudDriveCleaner.Facts

    private var home: URL!
    private var drive: URL!
    private var facts: [String: Facts] = [:]
    private var evicted: [URL] = []
    private var kept: Set<String> = []
    private var excluded: Set<String> = []
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("HHICloudDrive-\(UUID().uuidString)", isDirectory: true).standardizedFileURL
        drive = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        try FileManager.default.createDirectory(at: drive, withIntermediateDirectories: true)
        facts = [:]; evicted = []; kept = []; excluded = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private let mb: UInt64 = 1024 * 1024

    @discardableResult
    private func file(_ relative: String, in root: URL? = nil, downloaded: Bool = true, uploaded: Bool = true,
                      onMac: UInt64? = nil, size: UInt64, ageDays: Double = 1, ubiquitous: Bool = true) throws -> URL {
        let url = (root ?? drive).appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data())
        facts[url.standardizedFileURL.path] = Facts(
            isRegularFile: true, isPackage: false, isUbiquitous: ubiquitous,
            isDownloaded: ubiquitous && downloaded, isUploaded: ubiquitous && uploaded,
            allocatedBytes: downloaded ? (onMac ?? size) : 0, logicalBytes: size,
            modified: now.addingTimeInterval(-ageDays * 86400))
        return url
    }

    /// `spotlight` nil forces the folder walk; no test queries the real index.
    private func cleaner(entryCap: Int = 10_000, evictError: Error? = nil,
                         spotlight: [URL]? = nil) -> ICloudDriveCleaner {
        ICloudDriveCleaner(
            home: home,
            facts: { [unowned self] url in
                let path = url.standardizedFileURL.path
                if let fact = self.facts[path] { return fact }
                var isDir: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { return nil }
                // Folders not described are plain local folders.
                return Facts(isRegularFile: false, isPackage: false, isUbiquitous: false, isDownloaded: false,
                             isUploaded: false, allocatedBytes: 0, logicalBytes: 0, modified: nil)
            },
            evict: { [unowned self] url in
                if let evictError { throw evictError }
                self.evicted.append(url.standardizedFileURL)
            },
            isKept: { [unowned self] url in self.kept.contains { url.standardizedFileURL.path.hasPrefix($0) } },
            isExcluded: { [unowned self] path in self.excluded.contains { path.hasPrefix($0) } },
            now: { [unowned self] in self.now },
            entryCap: entryCap,
            candidateSearch: { _, _ in spotlight })
    }

    private func kinds(_ report: ICloudDriveCleaner.Report) -> [String: ICloudDriveCleaner.Kind] {
        Dictionary(uniqueKeysWithValues: report.findings.map { ($0.title, $0.kind) })
    }

    // MARK: - Scan

    func testEachFileLandsInItsGroup() throws {
        try file("Big Download.mov", size: 80 * mb)
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        try file("Old Survey.las", downloaded: false, size: 900 * mb, ageDays: 400)
        try file("Report.pdf", size: 30 * mb)
        try file("Report 2.pdf", downloaded: false, size: 30 * mb)
        try file("Small.txt", size: 1 * mb)
        let report = cleaner().scan()
        XCTAssertEqual(kinds(report), ["Big Download.mov": .downloadedCopy, "Setup.dmg": .installer,
                                       "Old Survey.las": .largeOld, "Report 2.pdf": .possibleCopy])
        XCTAssertFalse(report.isPartial)
    }

    func testAFileNotYetUploadedIsNeverListed() throws {
        try file("Fresh.mov", uploaded: false, size: 200 * mb)
        try file("Fresh.dmg", uploaded: false, size: 200 * mb)
        XCTAssertEqual(cleaner().scan().findings, [])
    }

    func testALocalOnlyFileIsLeftToTheRegularCleaner() throws {
        try file("Local.mov", size: 200 * mb, ubiquitous: false)
        XCTAssertEqual(cleaner().scan().findings, [])
    }

    func testCloudOnlyFilesCannotBeSelectedAndShowNothingOnThisMac() throws {
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let finding = try XCTUnwrap(cleaner().scan().findings.first)
        XCTAssertFalse(finding.canRemoveDownload)
        XCTAssertEqual(finding.bytesOnMac, 0)
        XCTAssertEqual(finding.bytesInICloud, 600 * mb)
    }

    func testADownloadedInstallerCanHaveItsDownloadRemoved() throws {
        try file("Setup.dmg", size: 600 * mb)
        let finding = try XCTUnwrap(cleaner().scan().findings.first)
        XCTAssertEqual(finding.kind, .installer)
        XCTAssertTrue(finding.canRemoveDownload)
    }

    func testANamedCopyNeedsASameSizedOriginalBesideIt() throws {
        // No "Notes.pdf" beside it, so it is just a large download.
        try file("Notes 2.pdf", size: 60 * mb)
        try file("Draft copy.key", size: 40 * mb)
        try file("Draft.key", size: 41 * mb)
        XCTAssertEqual(kinds(cleaner().scan()), ["Notes 2.pdf": .downloadedCopy])
    }

    func testOriginalNames() {
        func name(_ s: String) -> String? { ICloudDriveCleaner.originalName(for: URL(fileURLWithPath: "/x/" + s)) }
        XCTAssertEqual(name("Report 2.pdf"), "Report.pdf")
        XCTAssertEqual(name("Report copy.pdf"), "Report.pdf")
        XCTAssertEqual(name("Report copy 3.pdf"), "Report.pdf")
        XCTAssertNil(name("Report.pdf"))
        XCTAssertNil(name("Invoice 2026.pdf"), "a four-digit year is not a copy number")
    }

    func testDesktopAndDocumentsCountOnlyWhenTheyAreInICloud() throws {
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        try file("Movie.mov", in: documents, size: 300 * mb)
        XCTAssertEqual(cleaner().scan().findings, [], "a local Documents folder is not scanned")
        facts[documents.path] = Facts(isRegularFile: false, isPackage: false, isUbiquitous: true, isDownloaded: true,
                                      isUploaded: true, allocatedBytes: 0, logicalBytes: 0, modified: nil)
        XCTAssertEqual(kinds(cleaner().scan()), ["Movie.mov": .downloadedCopy])
    }

    func testTheLinksToDesktopAndDocumentsInsideICloudDriveAreNotWalkedTwice() throws {
        let documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        facts[documents.path] = Facts(isRegularFile: false, isPackage: false, isUbiquitous: true, isDownloaded: true,
                                      isUploaded: true, allocatedBytes: 0, logicalBytes: 0, modified: nil)
        try FileManager.default.createSymbolicLink(at: drive.appendingPathComponent("Documents"), withDestinationURL: documents)
        try file("Movie.mov", in: documents, size: 300 * mb)
        XCTAssertEqual(cleaner().scan().findings.count, 1)
    }

    func testKeepMarkersAndExclusionsProtectFiles() throws {
        let protected = try file("Projects/Keep/Big.mov", size: 300 * mb)
        let skipped = try file("Archive/Big2.mov", size: 300 * mb)
        kept = [protected.deletingLastPathComponent().path]
        excluded = [skipped.deletingLastPathComponent().path]
        XCTAssertEqual(cleaner().scan().findings, [])
    }

    func testAPackageIsNeverListed() throws {
        let package = drive.appendingPathComponent("Deck.key")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        facts[package.path] = Facts(isRegularFile: false, isPackage: true, isUbiquitous: true, isDownloaded: true,
                                    isUploaded: true, allocatedBytes: 900 * mb, logicalBytes: 900 * mb, modified: nil)
        try file("Deck.key/Data/movie.mov", size: 300 * mb)
        XCTAssertEqual(cleaner().scan().findings, [])
    }

    func testTheEntryCapMarksTheScanPartial() throws {
        for i in 0..<10 { try file("f\(i).mov", size: 80 * mb) }
        XCTAssertTrue(cleaner(entryCap: 3).scan().isPartial)
    }

    func testNoICloudDriveIsReported() throws {
        try FileManager.default.removeItem(at: drive)
        let report = cleaner().scan()
        XCTAssertTrue(report.iCloudDriveMissing)
        XCTAssertEqual(report.findings, [])
    }

    // MARK: - Spotlight candidates

    func testSpotlightCandidatesAreReadAndClassifiedLikeTheWalk() throws {
        let big = try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let local = try file("Local.mov", size: 200 * mb, ubiquitous: false)
        let report = cleaner(spotlight: [big, local, big]).scan()
        XCTAssertEqual(report.source, .spotlight)
        XCTAssertEqual(kinds(report), ["Setup.dmg": .installer], "duplicates and local files are dropped")
    }

    func testASpotlightCandidateOutsideTheScopeIsIgnored() throws {
        let outside = try file("Big.mov", in: home.appendingPathComponent("Movies"), size: 300 * mb)
        XCTAssertEqual(cleaner(spotlight: [outside]).scan().findings, [])
    }

    func testAFileInsideAPackageFromSpotlightIsIgnored() throws {
        let package = drive.appendingPathComponent("Deck.key")
        try FileManager.default.createDirectory(at: package, withIntermediateDirectories: true)
        facts[package.path] = Facts(isRegularFile: false, isPackage: true, isUbiquitous: true, isDownloaded: true,
                                    isUploaded: true, allocatedBytes: 0, logicalBytes: 0, modified: nil)
        let inner = try file("Deck.key/Data/movie.mov", size: 300 * mb)
        XCTAssertEqual(cleaner(spotlight: [inner]).scan().findings, [])
    }

    func testAnEmptySpotlightAnswerFallsBackToTheWalk() throws {
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let report = cleaner(spotlight: []).scan()
        XCTAssertEqual(report.source, .walk, "indexing off or excluded also answers with nothing")
        XCTAssertEqual(kinds(report), ["Setup.dmg": .installer])
    }

    func testSubtitlesUseTheHomeShorthandWhateverPathFormTheWalkReturns() throws {
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let finding = try XCTUnwrap(cleaner().scan().findings.first)
        XCTAssertTrue(finding.subtitle.hasPrefix("~/Library/Mobile Documents/"), finding.subtitle)
    }

    func testWhenSpotlightCannotAnswerTheFoldersAreWalked() throws {
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let report = cleaner(spotlight: nil).scan()
        XCTAssertEqual(report.source, .walk)
        XCTAssertEqual(kinds(report), ["Setup.dmg": .installer])
    }

    // MARK: - Remove Download

    func testRemoveDownloadEvictsAndCountsWhatItFreed() throws {
        try file("Big.mov", onMac: 70 * mb, size: 80 * mb)
        let c = cleaner()
        let result = c.removeDownloads(c.scan().findings)
        XCTAssertEqual(result.removed, 1)
        XCTAssertEqual(result.bytesFreed, 70 * mb)
        XCTAssertEqual(evicted.map(\.lastPathComponent), ["Big.mov"])
    }

    func testRemoveDownloadReadsTheStateAgainAndSkipsAChangedFile() throws {
        let url = try file("Big.mov", size: 80 * mb)
        let c = cleaner()
        let findings = c.scan().findings
        facts[url.path]?.isUploaded = false
        let result = c.removeDownloads(findings)
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(evicted, [])
    }

    func testRemoveDownloadRefusesAFindingOutsideTheScope() throws {
        let outside = home.appendingPathComponent("Movies/Big.mov")
        try file("Big.mov", in: home.appendingPathComponent("Movies"), size: 80 * mb)
        let finding = ICloudDriveCleaner.Finding(kind: .downloadedCopy, url: outside, title: "Big.mov", subtitle: "",
                                                 bytesOnMac: 80 * mb, bytesInICloud: 80 * mb, modified: nil,
                                                 canRemoveDownload: true)
        let result = cleaner().removeDownloads([finding])
        XCTAssertEqual(result.skipped, 1)
        XCTAssertEqual(evicted, [])
    }

    func testRemoveDownloadSkipsAFileMarkedKeepAfterTheScan() throws {
        let url = try file("Big.mov", size: 80 * mb)
        let c = cleaner()
        let findings = c.scan().findings
        kept = [url.path]
        XCTAssertEqual(c.removeDownloads(findings).skipped, 1)
        XCTAssertEqual(evicted, [])
    }

    func testAFailedEvictionIsReportedNotRetriedAnotherWay() throws {
        try file("Big.mov", size: 80 * mb)
        let c = cleaner(evictError: CocoaError(.fileWriteUnknown))
        let result = c.removeDownloads(c.scan().findings)
        XCTAssertEqual(result.removed, 0)
        XCTAssertEqual(result.errors.count, 1)
    }

    func testTheCleanerHasNoDeletePath() throws {
        // A lane on the external volume must not be read from a Debug test
        // host (AGENTS.md); CI still runs this.
        try XCTSkipIf("\(#filePath)".hasPrefix("/Volumes/"), "lane on an external volume")
        let source = try String(contentsOf: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/Storage/ICloudDriveCleaner.swift"), encoding: .utf8)
        for forbidden in ["removeItem(", "trashItem(", "unlink("] {
            XCTAssertFalse(source.contains(forbidden), "the iCloud Cleaner must not delete (\(forbidden))")
        }
    }

    // MARK: - Store

    @MainActor
    func testTheStoreNeverScansInTestsWithoutAnInjectedCleaner() {
        let store = ICloudCleanerStore(runMode: .unitTests)
        store.scan()
        XCTAssertEqual(store.state, .idle)
        XCTAssertNil(store.report)
    }

    @MainActor
    func testOnlyRemovableFindingsCanBeSelected() throws {
        try file("Big.mov", size: 80 * mb)
        try file("Setup.dmg", downloaded: false, size: 600 * mb)
        let store = ICloudCleanerStore(cleaner: cleaner())
        store.setReportForTest(cleaner().scan())
        for finding in store.report?.findings ?? [] { store.toggle(finding) }
        XCTAssertEqual(store.selectedFindings.map(\.title), ["Big.mov"])
        XCTAssertEqual(store.selectedBytes, 80 * mb)
    }

    /// A gate a detached scan or removal can block on until the test opens it.
    private final class Gate: @unchecked Sendable {
        private let semaphore = DispatchSemaphore(value: 0)
        private let lock = NSLock()
        private var entered = 0
        var entries: Int { lock.lock(); defer { lock.unlock() }; return entered }
        func pass() { lock.lock(); entered += 1; lock.unlock(); semaphore.wait() }
        func open(_ times: Int = 1) { for _ in 0..<times { semaphore.signal() } }
    }

    @MainActor
    private func waitUntil(_ condition: () -> Bool, timeout: TimeInterval = 5) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
    }

    /// A Stop followed by Rescan must not un-cancel the first scan, and the
    /// first scan must not write its result over the second's.
    @MainActor
    func testACancelledScanStaysCancelledAndWritesNothing() async throws {
        let gate = Gate()
        var calls = 0
        let first = try file("First.mov", size: 80 * mb)
        let blocking = ICloudDriveCleaner(
            home: home,
            facts: { [unowned self] url in self.facts[url.standardizedFileURL.path] ?? Facts(
                isRegularFile: false, isPackage: false, isUbiquitous: false, isDownloaded: false,
                isUploaded: false, allocatedBytes: 0, logicalBytes: 0, modified: nil) },
            evict: { _ in }, isKept: { _ in false }, isExcluded: { _ in false }, now: { [unowned self] in self.now },
            candidateSearch: { _, _ in
                calls += 1
                if calls == 1 { gate.pass() }   // the first scan blocks here
                return [first]
            })
        let store = ICloudCleanerStore(cleaner: blocking)
        store.scan()
        await waitUntil { gate.entries == 1 }
        store.cancel()
        XCTAssertEqual(store.state, .idle)
        store.scan()                               // the second scan runs straight through
        await waitUntil { store.state == .idle && store.report != nil }
        let secondReport = try XCTUnwrap(store.report)
        gate.open()                                // let the first scan finish late
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(store.report, secondReport, "the cancelled scan wrote nothing back")
        XCTAssertEqual(store.state, .idle)
    }

    /// Stop during a removal ends it between files.  It stays `.removing`
    /// until the file in hand is done, so nothing can start beside it, then
    /// says it was stopped, starts no scan, and leaves the evicted file
    /// cloud-only and the untried one still offered, unselected (Kody review
    /// on #430).
    @MainActor
    func testACancelledRemovalStartsNoScanAndLeavesStateAlone() async throws {
        let gate = Gate()
        var searches = 0
        try file("Big.mov", size: 80 * mb)
        try file("Setup.dmg", size: 600 * mb)
        let blocking = ICloudDriveCleaner(
            home: home,
            facts: { [unowned self] url in self.facts[url.standardizedFileURL.path] ?? Facts(
                isRegularFile: false, isPackage: false, isUbiquitous: false, isDownloaded: false,
                isUploaded: false, allocatedBytes: 0, logicalBytes: 0, modified: nil) },
            evict: { _ in gate.pass() },
            isKept: { _ in false }, isExcluded: { _ in false }, now: { [unowned self] in self.now },
            candidateSearch: { _, _ in searches += 1; return nil })
        let store = ICloudCleanerStore(cleaner: blocking)
        store.setReportForTest(blocking.scan())
        let searchesBefore = searches
        for finding in store.report?.findings ?? [] { store.toggle(finding) }
        store.removeSelectedDownloads()
        await waitUntil { gate.entries == 1 }
        store.cancel()
        XCTAssertEqual(store.state, .removing, "a file is still being removed, so nothing else may start")
        store.scan()
        XCTAssertEqual(searches, searchesBefore, "no scan starts beside a removal that is stopping")
        gate.open(2)
        await waitUntil { store.state == .idle }
        XCTAssertEqual(gate.entries, 1, "the second file was never tried")
        XCTAssertEqual(searches, searchesBefore, "no scan was started after the stopped removal")
        let summary = try XCTUnwrap(store.lastSummary)
        XCTAssertTrue(summary.hasPrefix("Removed 1 download"), summary)
        XCTAssertTrue(summary.contains("Stopped before every download was removed."), summary)
        XCTAssertFalse(summary.contains("could not be removed"), "a stop is not a failure:  \(summary)")
        // The evicted file is cloud-only now; the file the stop skipped is
        // still offered.  A finished removal clears the selection, stopped
        // or not, so nothing is removed later without a fresh choice.
        let offered = (store.report?.findings ?? []).filter(\.canRemoveDownload)
        XCTAssertEqual(offered.count, 1, "only the untried file is still offered")
        XCTAssertTrue(store.selectedIds.isEmpty, "a finished removal leaves nothing selected")
    }

    /// A scan stopped before its task starts never runs (Kody review on #430).
    @MainActor
    func testAScanStoppedBeforeItStartsNeverRuns() async throws {
        var searches = 0
        try file("Big.mov", size: 80 * mb)
        let counting = ICloudDriveCleaner(
            home: home,
            facts: { [unowned self] url in self.facts[url.standardizedFileURL.path] ?? Facts(
                isRegularFile: false, isPackage: false, isUbiquitous: false, isDownloaded: false,
                isUploaded: false, allocatedBytes: 0, logicalBytes: 0, modified: nil) },
            evict: { _ in },
            isKept: { _ in false }, isExcluded: { _ in false }, now: { [unowned self] in self.now },
            candidateSearch: { _, _ in searches += 1; return nil })
        let store = ICloudCleanerStore(cleaner: counting)
        store.scan()
        store.cancel()                           // same main-actor turn:  the task has not started
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(searches, 0, "the stopped scan never asked for candidates")
        XCTAssertNil(store.report)
        XCTAssertEqual(store.state, .idle)
    }

    /// Leaving the view stops a scan, never a confirmed removal:  the removal
    /// finishes, its summary is kept and the report shows the files as
    /// cloud-only, without a rescan.
    @MainActor
    func testLeavingTheViewLetsAConfirmedRemovalFinish() async throws {
        let gate = Gate()
        var searches = 0
        try file("Big.mov", size: 80 * mb)
        try file("Setup.dmg", size: 600 * mb)
        let blocking = ICloudDriveCleaner(
            home: home,
            facts: { [unowned self] url in self.facts[url.standardizedFileURL.path] ?? Facts(
                isRegularFile: false, isPackage: false, isUbiquitous: false, isDownloaded: false,
                isUploaded: false, allocatedBytes: 0, logicalBytes: 0, modified: nil) },
            evict: { _ in gate.pass() },
            isKept: { _ in false }, isExcluded: { _ in false }, now: { [unowned self] in self.now },
            candidateSearch: { _, _ in searches += 1; return nil })
        let store = ICloudCleanerStore(cleaner: blocking)
        store.setReportForTest(blocking.scan())
        let searchesBefore = searches
        for finding in store.report?.findings ?? [] { store.toggle(finding) }
        store.removeSelectedDownloads()
        await waitUntil { gate.entries == 1 }
        store.cancelScan()                       // what leaving the view does
        XCTAssertEqual(store.state, .removing)
        gate.open(2)
        await waitUntil { store.state == .idle }
        XCTAssertEqual(store.lastSummary?.hasPrefix("Removed 2 downloads"), true, store.lastSummary ?? "nil")
        XCTAssertEqual(searches, searchesBefore, "the report is updated in place, not by a rescan")
        let findings = try XCTUnwrap(store.report?.findings)
        XCTAssertEqual(findings.map(\.title), ["Setup.dmg"], "the removed downloaded copy leaves the list")
        XCTAssertEqual(findings.first?.canRemoveDownload, false)
        XCTAssertEqual(findings.first?.bytesOnMac, 0)
    }

    func testTheBadgeNamesTheICloudChoice() {
        XCTAssertEqual(CleanTier.badge(tier: .extreme, iCloud: true), "Stays in iCloud")
        XCTAssertEqual(CleanTier.badge(tier: .extreme, iCloud: false), CleanTier.extreme.badge)
    }
}
