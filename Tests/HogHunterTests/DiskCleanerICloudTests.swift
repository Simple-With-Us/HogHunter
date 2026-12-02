import XCTest
@testable import HogHunter

/// HH-250:  Desktop and Documents can live in iCloud Drive.  The Large & Old
/// Files scan used to list iCloud files that are not even downloaded (no
/// space on this Mac) at their full size, and a clean sent them to the Trash,
/// which deletes them from iCloud everywhere and frees nothing until the
/// Trash is emptied.  No test here reads or evicts a real iCloud file:  both
/// seams are injected.
final class DiskCleanerICloudTests: XCTestCase {
    private var home: URL!
    private var documents: URL!
    private var file: URL!
    private var trashed: [URL] = []
    private var evicted: [URL] = []

    override func setUpWithError() throws {
        home = FileManager.default.temporaryDirectory
            .appendingPathComponent("HHICloud-\(UUID().uuidString)", isDirectory: true)
        documents = home.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        // 21 MB untouched for a year:  over the "old" line.
        file = documents.appendingPathComponent("survey.las")
        try Data(repeating: 0x5A, count: 21 * 1024 * 1024).write(to: file)
        let yearAgo = Date().addingTimeInterval(-365 * 24 * 3600)
        try FileManager.default.setAttributes([.modificationDate: yearAgo], ofItemAtPath: file.path)
        trashed = []
        evicted = []
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: home)
    }

    private func state(ubiquitous: Bool = true, downloaded: Bool = true, uploaded: Bool = true,
                       regular: Bool = true, bytes: UInt64 = 30 << 20) -> DiskCleaner.CloudFileState {
        DiskCleaner.CloudFileState(isUbiquitous: ubiquitous, isDownloaded: downloaded, isUploaded: uploaded,
                                   isRegularFile: regular, allocatedBytes: bytes)
    }

    private func cleaner(_ cloud: DiskCleaner.CloudFileState?, evictError: Error? = nil) -> DiskCleaner {
        DiskCleaner(freeBytesProvider: { nil },
                    moveToTrash: { [unowned self] in self.trashed.append($0) },
                    homeDirectory: home,
                    cloudStateProvider: { _ in cloud },
                    evictCloudItem: { [unowned self] url in
                        if let evictError { throw evictError }
                        self.evicted.append(url)
                    })
    }

    private func scanned(_ cloud: DiskCleaner.CloudFileState?) -> [CleanItem] {
        cleaner(cloud).scanLargeAndOldFiles().filter { $0.url.lastPathComponent == "survey.las" }
    }

    // MARK: - Scan

    func testAnICloudFileThatIsNotDownloadedIsNotOffered() {
        XCTAssertEqual(scanned(state(downloaded: false, bytes: 0)), [])
    }

    func testAnICloudFileNotYetUploadedIsNotOffered() {
        XCTAssertEqual(scanned(state(uploaded: false)), [])
    }

    func testAnUnreadableCloudStateIsNotOffered() {
        XCTAssertEqual(scanned(nil), [])
    }

    func testAnICloudPackageIsNotOffered() {
        XCTAssertEqual(scanned(state(regular: false)), [])
    }

    func testADownloadedUploadedICloudFileIsOfferedAsRemoveDownload() throws {
        let item = try XCTUnwrap(scanned(state(bytes: 30 << 20)).first)
        XCTAssertTrue(item.keepsInCloud)
        XCTAssertEqual(item.bytes, 30 << 20, "sized by what it takes on this Mac")
        XCTAssertTrue(item.detail?.hasPrefix(DiskCleaner.keepsInCloudDetail) == true)
        XCTAssertFalse(item.isSelected)
    }

    func testADownloadedICloudFileSmallerThanTheLinesLocallyIsNotOffered() {
        XCTAssertEqual(scanned(state(bytes: 1 << 20)), [])
    }

    func testALocalOnlyFileIsStillOfferedForTheTrash() throws {
        let item = try XCTUnwrap(scanned(state(ubiquitous: false)).first)
        XCTAssertFalse(item.keepsInCloud)
    }

    // MARK: - Clean

    private func item(keepsInCloud: Bool) -> CleanItem {
        var item = CleanItem(category: .largeAndOldFiles, title: "survey.las", subtitle: "~/Documents/survey.las",
                             url: file, bytes: 30 << 20, fileCount: 1, lastModified: nil, isSelected: true)
        item.keepsInCloud = keepsInCloud
        return item
    }

    private func clean(_ item: CleanItem, _ cloud: DiskCleaner.CloudFileState?, evictError: Error? = nil) async -> CleanResult {
        await cleaner(cloud, evictError: evictError).clean(items: [item], tier: .extreme, createSnapshot: false,
                                                           exclusions: CleanerExclusions())
    }

    func testCleaningAnICloudFileRemovesOnlyTheDownload() async {
        let result = await clean(item(keepsInCloud: true), state(bytes: 30 << 20))
        XCTAssertEqual(evicted, [file])
        XCTAssertEqual(trashed, [], "an iCloud file never goes to the Trash")
        XCTAssertEqual(result.itemsRemoved, 1)
        XCTAssertEqual(result.bytesReclaimed, 30 << 20)
    }

    func testAFileThatMovedIntoICloudSinceTheScanIsNotTrashed() async {
        let result = await clean(item(keepsInCloud: false), state(uploaded: false))
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(evicted, [])
        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertFalse(result.errors.isEmpty)
    }

    func testAFileThatMovedIntoICloudAndIsSafeIsEvictedNotTrashed() async {
        _ = await clean(item(keepsInCloud: false), state())
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(evicted, [file])
    }

    func testAnUnreadableStateAtCleanTimeTouchesNothing() async {
        for keeps in [true, false] {
            let result = await clean(item(keepsInCloud: keeps), nil)
            XCTAssertEqual(result.itemsRemoved, 0)
            XCTAssertFalse(result.errors.isEmpty)
        }
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(evicted, [])
    }

    func testARemoveDownloadItemThatIsNoLongerInICloudIsNotTrashed() async {
        let result = await clean(item(keepsInCloud: true), state(ubiquitous: false))
        XCTAssertEqual(trashed, [], "the owner agreed to remove a download, not to delete a file")
        XCTAssertEqual(evicted, [])
        XCTAssertFalse(result.errors.isEmpty)
    }

    func testAFailedEvictionIsReportedAndNeverFallsBackToTheTrash() async {
        let result = await clean(item(keepsInCloud: true), state(), evictError: CocoaError(.fileWriteUnknown))
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertFalse(result.errors.isEmpty)
    }

    /// The scan never offers a link here, so a link at clean time is a stale
    /// item.  Its target's children could be iCloud files in Documents; the
    /// clean must not trash them without asking iCloud.
    func testAnItemThatBecameALinkIsRefusedAndNothingIsTrashed() async throws {
        let folder = documents.appendingPathComponent("Project", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 1024).write(to: folder.appendingPathComponent("inside.dat"))
        let link = documents.appendingPathComponent("survey-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        var stale = CleanItem(category: .largeAndOldFiles, title: "survey-link", subtitle: "~/Documents/survey-link",
                              url: link, bytes: 30 << 20, fileCount: 1, lastModified: nil, isSelected: true)
        stale.keepsInCloud = false
        let result = await clean(stale, state(ubiquitous: false))
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(evicted, [])
        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertFalse(result.errors.isEmpty)
    }

    func testALocalOnlyFileStillGoesToTheTrash() async {
        let result = await clean(item(keepsInCloud: false), state(ubiquitous: false))
        XCTAssertEqual(trashed, [file])
        XCTAssertEqual(evicted, [])
        XCTAssertEqual(result.itemsRemoved, 1)
    }
}
