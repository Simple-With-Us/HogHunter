import XCTest
@testable import HogHunter

/// HH-285: two folders of build output sat off the home volume, where the Disk
/// Cleaner had refused every path, so each was a hand clean: the folder Xcode's
/// Locations setting names for DerivedData, and the roots seats stage under
/// `/Volumes/External/mm-dd`.  Both are listed now, one row each and off by
/// default, and a row is offered only when what is in the folder says Xcode
/// wrote it.  Z Code's model-io logs are listed the same way.  No test here
/// reads `/Volumes` or Xcode's real preferences: the setting and the staging
/// folder are injected, and every refusal is built from a folder the test
/// writes itself.
final class DiskCleanerOffHomeDerivedDataTests: XCTestCase {
    private let fm = FileManager.default
    /// The fixture at its physical path: `/var` is a link on a Mac, and a root
    /// is refused when its path runs through one.
    private var base: URL!
    private var home: URL!
    private var setting: URL!
    private var staged: URL!
    private var trashed: [URL] = []

    static let nameAlphabet = "abcdefghijklmnopqrstuvwxyz"
    static let session = "312eef5a-9c13-4aec-b943-312a6d4a1433"
    static let workspace = "/Users/dev/Code/BotFleet/BotFleet.xcodeproj/project.xcworkspace"

    override func setUpWithError() throws {
        let sandbox = fm.temporaryDirectory.appendingPathComponent("HHOffHome-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        base = URL(fileURLWithPath: try XCTUnwrap(OffHomeDerivedData.physicalPath(sandbox.path)), isDirectory: true)
        home = base.appendingPathComponent("home", isDirectory: true)
        setting = base.appendingPathComponent("DerivedData", isDirectory: true)
        staged = base.appendingPathComponent("mm-dd", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        try fm.createDirectory(at: setting, withIntermediateDirectories: true)
        try fm.createDirectory(at: staged, withIntermediateDirectories: true)
        trashed = []
    }

    override func tearDownWithError() throws {
        try? fm.removeItem(at: base)
    }

    // MARK: - Fixture

    @discardableResult
    private func folder(_ url: URL) throws -> URL {
        try fm.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func write(_ data: Data, to url: URL) throws -> URL {
        try folder(url.deletingLastPathComponent())
        try data.write(to: url)
        return url
    }

    private func infoPlist(naming workspace: String?) throws -> Data {
        var plist: [String: Any] = ["LastAccessedDate": Date()]
        if let workspace { plist["WorkspacePath"] = workspace }
        return try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
    }

    /// What Xcode leaves in a project folder of DerivedData after a build.
    private func builtProject(_ name: String, under root: URL) throws -> URL {
        let project = try folder(root.appendingPathComponent(name, isDirectory: true))
        for path in ["Build/Products/Debug", "Build/Intermediates.noindex", "Logs/Build", "SourcePackages/checkouts"] {
            _ = try folder(project.appendingPathComponent(path, isDirectory: true))
        }
        try write(Data("{\"dummyState\":{}}".utf8), to: project.appendingPathComponent("SourcePackages/workspace-state.json"))
        try write(infoPlist(naming: DiskCleanerOffHomeDerivedDataTests.workspace),
                  to: project.appendingPathComponent("info.plist"))
        try write(Data(repeating: 0x41, count: 64 * 1024), to: project.appendingPathComponent("Build/Products/Debug/App.o"))
        return project
    }

    /// What `xcodebuild -derivedDataPath` leaves: a project folder's shape,
    /// with one of Xcode's caches beside `Build`.
    private func stagedRoot(_ name: String, under root: URL) throws -> URL {
        let staged = try builtProject(name, under: root)
        try write(Data(repeating: 0x42, count: 32 * 1024),
                  to: staged.appendingPathComponent("ModuleCache.noindex/Session.modulecache"))
        return staged
    }

    private func sharedCache(_ name: String = "ModuleCache.noindex") throws -> URL {
        let cache = try folder(setting.appendingPathComponent(name, isDirectory: true))
        try write(Data(repeating: 0x43, count: 16 * 1024), to: cache.appendingPathComponent("Session.modulecache"))
        return cache
    }

    /// A cleaner whose Xcode names `folder` for DerivedData and whose staged
    /// roots sit in `staging`; no test reads the real ones.
    private func cleaner(xcodeNames: Bool = true, staging: URL? = nil, folder named: URL? = nil) -> DiskCleaner {
        let named = (named ?? setting).path
        let stagingRoot = staging ?? staged
        return DiskCleaner(
            freeBytesProvider: { nil },
            moveToTrash: { [unowned self] in self.trashed.append($0) },
            scanUptime: { 0 },
            mountPathsProvider: { [] },
            homeDirectory: home,
            xcodeDerivedDataSettingProvider: { xcodeNames ? named : nil },
            stagedDerivedDataRoot: stagingRoot)
    }

    private func exclusions(keeping categories: [CleanCategory]) -> CleanerExclusions {
        var result = CleanerExclusions()
        result.excludedCategories = Set(CleanCategory.allCases.filter { !categories.contains($0) }.map(\.rawValue))
        return result
    }

    private func mount(_ path: String, local: Bool) -> MountedDriveMountRecord {
        MountedDriveMountRecord(path: path, source: local ? "/dev/disk1" : "server:/share",
                                flags: local ? UInt32(MNT_LOCAL) : 0, blockSize: 4096, blocks: 1, availableBlocks: 1)
    }

    private var offHomeTitles: (String) -> Bool {
        { $0.contains("(Custom Location)") || $0.hasPrefix("Staged Xcode Build Root") }
    }

    private func offHomeRows(_ items: [CleanItem]) -> [CleanItem] {
        items.filter { offHomeTitles($0.title) }
    }

    private func developerRows(_ cleaner: DiskCleaner) -> [CleanItem] {
        offHomeRows(cleaner.scanDeveloper())
    }

    // MARK: - What says a folder is Xcode's

    func testAProjectFolderXcodeBuiltIsXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        XCTAssertNil(XcodeDerivedDataShape.settingChildRefusal(at: project))
    }

    func testAResolutionThatNeverReachedABuildIsXcodes() throws {
        let project = try folder(setting.appendingPathComponent("Clutch-web-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", isDirectory: true))
        _ = try folder(project.appendingPathComponent("Logs/Build", isDirectory: true))
        _ = try folder(project.appendingPathComponent("SourcePackages/checkouts", isDirectory: true))
        try write(Data("{}".utf8), to: project.appendingPathComponent("SourcePackages/workspace-state.json"))
        XCTAssertNil(XcodeDerivedDataShape.settingChildRefusal(at: project))
    }

    func testAFolderWithAnythingElseAtTheTopIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(Data("keep".utf8), to: project.appendingPathComponent("notes.txt"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "it holds something Xcode did not write")
    }

    func testAFolderWithNeitherABuildNorAResolutionIsNotXcodes() throws {
        let project = try folder(setting.appendingPathComponent("Notes-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", isDirectory: true))
        _ = try folder(project.appendingPathComponent("Logs/Build", isDirectory: true))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project),
                       "nothing here says Xcode built or resolved a project")
    }

    func testAFolderHoldingALinkAtTheTopIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let elsewhere = try folder(setting.appendingPathComponent("elsewhere", isDirectory: true))
        try fm.removeItem(at: project.appendingPathComponent("Logs"))
        try fm.createSymbolicLink(at: project.appendingPathComponent("Logs"), withDestinationURL: elsewhere)
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "it holds a link")
    }

    func testABuildHoldingSomethingElseIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(Data("keep".utf8), to: project.appendingPathComponent("Build/notes.txt"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "Build holds something Xcode did not write")
    }

    func testASourcePackagesHoldingSomethingElseIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(Data("keep".utf8), to: project.appendingPathComponent("SourcePackages/keep.bin"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project),
                       "SourcePackages holds something SwiftPM did not write")
    }

    func testABuiltFolderWithoutAnInfoPlistIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try fm.removeItem(at: project.appendingPathComponent("info.plist"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "no info.plist beside Build")
    }

    func testAnInfoPlistThatNamesNoWorkspaceIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(infoPlist(naming: nil), to: project.appendingPathComponent("info.plist"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "info.plist does not read as Xcode's")
    }

    func testAnInfoPlistThatDoesNotReadIsNotXcodes() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(Data("not a plist".utf8), to: project.appendingPathComponent("info.plist"))
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "info.plist does not read as Xcode's")
    }

    func testAnInfoPlistThatIsALinkIsRefusedBeforeItIsRead() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let elsewhere = try write(infoPlist(naming: DiskCleanerOffHomeDerivedDataTests.workspace),
                                  to: setting.appendingPathComponent("elsewhere.plist"))
        try fm.removeItem(at: project.appendingPathComponent("info.plist"))
        try fm.createSymbolicLink(at: project.appendingPathComponent("info.plist"), withDestinationURL: elsewhere)
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: project), "it holds a link")
    }

    func testASharedCacheIsKnownByItsExactName() throws {
        let cache = try sharedCache()
        XCTAssertNil(XcodeDerivedDataShape.settingChildRefusal(at: cache))
    }

    func testASharedCachesContentUnderAnyOtherNameIsNotXcodes() throws {
        let cache = try sharedCache("SessionData.noindex")
        XCTAssertEqual(XcodeDerivedDataShape.settingChildRefusal(at: cache), "it holds something Xcode did not write")
    }

    func testABuildRootXcodeWroteIsXcodes() throws {
        let root = try stagedRoot("j7-ios", under: staged)
        XCTAssertNil(XcodeDerivedDataShape.buildRootRefusal(at: root))
    }

    func testABuildRootWithoutAnInfoPlistIsNotXcodes() throws {
        let root = try stagedRoot("j7-ios", under: staged)
        try fm.removeItem(at: root.appendingPathComponent("info.plist"))
        XCTAssertEqual(XcodeDerivedDataShape.buildRootRefusal(at: root), "info.plist is not a small plain file")
    }

    func testABuildRootIsAskedForMoreThanAProjectFolder() throws {
        // A project folder's shape without a cache beside Build is Xcode's own
        // where Xcode keeps its DerivedData.  A root is wherever a seat put it,
        // so that alone is not enough.
        let root = try builtProject("j7-ios", under: staged)
        XCTAssertEqual(XcodeDerivedDataShape.buildRootRefusal(at: root), "no Xcode cache sits beside Build")
    }

    func testABuildRootWithoutLogsOrIndexBesideBuildIsNotXcodes() throws {
        let root = try stagedRoot("j7-ios", under: staged)
        try fm.removeItem(at: root.appendingPathComponent("Logs"))
        XCTAssertEqual(XcodeDerivedDataShape.buildRootRefusal(at: root), "neither Logs nor Index.noindex sits beside Build")
    }

    func testABuildRootThatOnlyResolvedIsNotARoot() throws {
        let root = try folder(staged.appendingPathComponent("j7-ios", isDirectory: true))
        _ = try folder(root.appendingPathComponent("Logs/Build", isDirectory: true))
        _ = try folder(root.appendingPathComponent("SourcePackages/checkouts", isDirectory: true))
        try write(Data("{}".utf8), to: root.appendingPathComponent("SourcePackages/workspace-state.json"))
        XCTAssertEqual(XcodeDerivedDataShape.buildRootRefusal(at: root), "Build is not a folder")
    }

    // MARK: - The setting and the roots

    func testTheSettingMustNameAnAbsoluteFolderOtherThanTheDefault() {
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: nil, home: home))
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: "  ", home: home))
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: "DerivedData/elsewhere", home: home))
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: "/Volumes/External/\0", home: home))
        let named = URL(fileURLWithPath: "/Volumes/External/Excluded/Xcode/DerivedData", isDirectory: true)
        XCTAssertEqual(OffHomeDerivedData.settingFolder(setting: named.path, home: home), named)
    }

    func testTheDefaultFolderIsTheOneTheDeveloperListAlreadyHas() throws {
        let fallback = try folder(home.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true))
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: fallback.path + "/../DerivedData", home: home))
        try fm.createSymbolicLink(at: home.appendingPathComponent("dd-link"), withDestinationURL: fallback)
        XCTAssertNil(OffHomeDerivedData.settingFolder(setting: home.appendingPathComponent("dd-link").path, home: home))
        XCTAssertNotNil(OffHomeDerivedData.settingFolder(setting: setting.path, home: home))
    }

    func testTheSettingIsReadFromXcodesPreferencesFile() throws {
        let preferences = home.appendingPathComponent(OffHomeDerivedData.xcodePreferencesPath)
        XCTAssertNil(OffHomeDerivedData.readSetting(in: home), "no file, no setting")
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["IDECustomDerivedDataLocation": setting.path, "Other": 1], format: .binary, options: 0)
        try write(plist, to: preferences)
        XCTAssertEqual(OffHomeDerivedData.readSetting(in: home), setting.path)
        try write(Data("not a plist".utf8), to: preferences)
        XCTAssertNil(OffHomeDerivedData.readSetting(in: home))
    }

    func testARootIsRefusedUnlessItIsARealFolderThatCanBeRead() throws {
        XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: base.appendingPathComponent("absent")), "it cannot be read")
        let file = try write(Data("x".utf8), to: base.appendingPathComponent("a-file"))
        XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: file), "it is not a real folder")
        XCTAssertNil(OffHomeDerivedData.rootRefusal(at: setting))
    }

    func testARootReachedThroughALinkIsRefused() throws {
        try fm.createSymbolicLink(at: base.appendingPathComponent("link"), withDestinationURL: setting)
        let throughLink = base.appendingPathComponent("link", isDirectory: true)
        XCTAssertEqual(OffHomeDerivedData.physicalPath(throughLink.path), setting.path)
        XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: throughLink), "its path runs through a link")
    }

    func testARootInsideAFleetTreeIsRefused() throws {
        for tree in ["apps/lanes/x/mm-dd", "Code/mm-dd", "work/.muse/mm-dd"] {
            let root = try folder(base.appendingPathComponent(tree, isDirectory: true))
            XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: root), "it lies in a tree that holds the fleet's work", tree)
        }
    }

    func testARootOnANetworkVolumeIsRefusedAndOnlyTheTableIsAsked() throws {
        let root = try stagedRoot("j7-ios", under: staged)
        XCTAssertNil(OffHomeDerivedData.rootRefusal(at: root, mounts: [mount("/", local: true)]), "a local disk")
        // The first folder of the fixture's path stands in for a share.
        let share = "/" + (try XCTUnwrap(OffHomeDerivedData.physicalPath(base.path)).split(separator: "/").first ?? "")
        XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: root, mounts: [mount("/", local: true), mount(share, local: false)]),
                       "it is on a network volume")
        XCTAssertEqual(OffHomeDerivedData.rootRefusal(at: root, mounts: []), "its volume is not in the mount table")
    }

    func testTheVolumeOfAPathIsTheLongestMountPointThatCoversIt() {
        let path = "/Volumes/External/mm-dd/j7-ios"
        XCTAssertNil(OffHomeDerivedData.volumeRefusal(path, mounts: [mount("/", local: false), mount("/Volumes/External", local: true)]))
        XCTAssertEqual(OffHomeDerivedData.volumeRefusal(path, mounts: [mount("/", local: true), mount("/Volumes/external", local: false)]),
                       "it is on a network volume", "the mount point is matched without regard to case")
        XCTAssertEqual(OffHomeDerivedData.volumeRefusal("/Volumes/External/mm-dd-other", mounts: [mount("/Volumes/External/mm-dd", local: true)]),
                       "its volume is not in the mount table")
    }

    /// The path gate reads every folder above a path on the way down, so the
    /// way down to a named root is let through too, and nothing else is.
    func testThePathGateLetsThroughOnlyTheNamedRootsAndTheWayDownToThem() {
        let root = "/Volumes/External/mm-dd"
        let named = DirectorySizeWalker.accessPolicy(mountPaths: [], allowing: [root])
        XCTAssertTrue(named("\(root)/j7-ios"), "below the root")
        XCTAssertTrue(named(root), "the root")
        XCTAssertTrue(named("/Volumes/External"), "on the way down to the root")
        XCTAssertTrue(named("/Volumes"), "on the way down to the root")
        XCTAssertFalse(named("/Volumes/External/mm-dd-other/j7-ios"), "a folder whose name starts like the root's")
        XCTAssertFalse(named("/Volumes/Other/mm-dd/j7-ios"), "another disk")
        let unnamed = DirectorySizeWalker.accessPolicy(mountPaths: [], allowing: [])
        XCTAssertFalse(unnamed("\(root)/j7-ios"), "with no root named, the volume stays refused")
        XCTAssertFalse(unnamed("/Volumes"))
        XCTAssertTrue(unnamed("/Users/dev/Library/Caches/x"))
    }

    // MARK: - Rows

    func testXcodesProjectsAndSharedCachesAreListedOneRowEachOffByDefault() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let cache = try sharedCache()
        let rows = developerRows(cleaner())
        XCTAssertEqual(rows.map { $0.url.path }.sorted(), [project.path, cache.path])
        let built = rows.first { $0.url == project }
        let shared = rows.first { $0.url == cache }
        XCTAssertEqual(built?.title, "Xcode DerivedData (Custom Location): BotFleet-server", "the hash says nothing to a person")
        XCTAssertEqual(built?.subtitle, project.path, "a person sees exactly where it is")
        XCTAssertEqual(built?.category, .developer)
        XCTAssertEqual((built?.bytes ?? 0) >= 64 * 1024, true)
        XCTAssertEqual(built?.detail,
                       "Build output of one Xcode project, where its setting keeps DerivedData; Xcode rebuilds it on demand.\u{00A0} Select only when no build is running")
        XCTAssertEqual(built?.isSelected, false)
        XCTAssertEqual(shared?.title, "Xcode Shared Cache (Custom Location): Module Cache")
        XCTAssertEqual((shared?.detail ?? "").hasPrefix("Xcode's shared cache, where its setting keeps DerivedData; it fills again as projects build.\u{00A0} Select only when no build is running"), true)
        XCTAssertEqual(shared?.isSelected, false)
    }

    func testAFolderXcodeDidNotWriteIsNotListedBesideTheOnesItDid() throws {
        _ = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try write(Data("keep".utf8), to: setting.appendingPathComponent("Notes/notes.txt"))
        XCTAssertEqual(developerRows(cleaner()).map(\.title), ["Xcode DerivedData (Custom Location): BotFleet-server"])
    }

    func testAProjectWhoseNameIsNotXcodesIsStillKnownByWhatIsInIt() throws {
        _ = try builtProject("Notes", under: setting)
        XCTAssertEqual(developerRows(cleaner()).map(\.title), ["Xcode DerivedData (Custom Location): Notes"])
    }

    func testNothingIsListedWhileXcodeNamesNoFolderAndNothingIsStaged() throws {
        _ = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        XCTAssertTrue(developerRows(cleaner(xcodeNames: false, staging: base.appendingPathComponent("absent"))).isEmpty)
    }

    func testNothingIsListedWhileXcodesFolderLiesInAFleetTree() throws {
        let muse = try folder(base.appendingPathComponent("work/.muse/DerivedData", isDirectory: true))
        _ = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: muse)
        XCTAssertTrue(developerRows(cleaner(xcodeNames: true, folder: muse)).isEmpty)
    }

    func testAChildThatIsALinkIsNotListed() throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try fm.createSymbolicLink(at: setting.appendingPathComponent("Linked-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)"), withDestinationURL: project)
        XCTAssertEqual(developerRows(cleaner()).map { $0.url.path }, [project.path])
    }

    func testStagedRootsAreListedOneRowEachAndOnlyWhenXcodeWroteThem() throws {
        let good = try stagedRoot("j7-ios", under: staged)
        let notes = try folder(staged.appendingPathComponent("notes", isDirectory: true))
        try write(Data("keep".utf8), to: notes.appendingPathComponent("todo.txt"))
        let rows = developerRows(cleaner(xcodeNames: false))
        XCTAssertEqual(rows.map(\.url), [good])
        XCTAssertEqual(rows.first?.title, "Staged Xcode Build Root (j7-ios)")
        XCTAssertEqual(rows.first?.category, .developer)
        XCTAssertEqual(rows.first?.detail,
                       "DerivedData a verify build staged on the external drive; Xcode rebuilds it on demand.\u{00A0} Select only when no build is running")
        XCTAssertEqual(rows.first?.isSelected, false)
    }

    func testAStagedRootInsideAFleetTreeIsNotListed() throws {
        let lanes = try folder(base.appendingPathComponent("apps/lanes/zc", isDirectory: true))
        _ = try stagedRoot("j7-ios", under: lanes)
        XCTAssertTrue(developerRows(cleaner(xcodeNames: false, staging: lanes)).isEmpty)
    }

    func testAStagingFolderReachedThroughALinkIsNotListed() throws {
        _ = try stagedRoot("j7-ios", under: staged)
        try fm.createSymbolicLink(at: base.appendingPathComponent("mm-link"), withDestinationURL: staged)
        XCTAssertTrue(developerRows(cleaner(xcodeNames: false, staging: base.appendingPathComponent("mm-link"))).isEmpty)
    }

    func testAKeepMarkerInsideAProjectKeepsItsRow() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        XCTAssertTrue(fm.createFile(atPath: project.appendingPathComponent("Build/Products/Debug/\(KeepSentinel.fileName)").path, contents: Data()))
        let cleaner = cleaner()
        XCTAssertTrue(developerRows(cleaner).isEmpty, "a marker the bounded walk can see hides the row")
        XCTAssertFalse(cleaner.isSafeToDelete(url: project, category: .developer))
        let report = await cleaner.scan(exclusions: exclusions(keeping: [.developer]))
        XCTAssertTrue(offHomeRows(report.categories.flatMap(\.items)).isEmpty)
    }

    // MARK: - A partial size

    /// A partial scan stops the regimen recording a run, and it never selects
    /// this row, so a project that cannot be sized exactly would hold the
    /// regimen in a retry forever.
    func testAProjectSizedOnlyAsALowerBoundDoesNotMakeTheScanPartial() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        try fm.createSymbolicLink(at: project.appendingPathComponent("Build/Products/Debug/link"),
                                  withDestinationURL: project.appendingPathComponent("Build/Products/Debug/App.o"))
        let cleaner = cleaner()
        let report = await cleaner.scan(exclusions: exclusions(keeping: [.developer]))
        let row = try XCTUnwrap(offHomeRows(report.categories.flatMap(\.items)).first)
        XCTAssertEqual(row.url, project)
        XCTAssertEqual(row.isApproximate, true, "the row still says its size is a lower bound")
        XCTAssertFalse(report.isPartial)
        XCTAssertEqual(report.incompleteCategories, [])
    }

    func testAnyOtherDeveloperRowSizedOnlyAsALowerBoundStillMakesTheScanPartial() async throws {
        _ = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let yarn = try folder(home.appendingPathComponent("Library/Caches/Yarn", isDirectory: true))
        try write(Data(repeating: 65, count: 4096), to: yarn.appendingPathComponent("data.bin"))
        try fm.createSymbolicLink(at: yarn.appendingPathComponent("link"), withDestinationURL: yarn.appendingPathComponent("data.bin"))
        let report = await cleaner().scan(exclusions: exclusions(keeping: [.developer]))
        XCTAssertTrue(report.isPartial)
        XCTAssertEqual(report.incompleteCategories, [.developer])
    }

    /// One real project folder is past the 25,000 entry cap, against a quick
    /// scan's 30,000 in all.
    func testOffVolumeRowsDoNotSpendTheScansEntryBudget() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let products = project.appendingPathComponent("Build/Products/Debug")
        for entry in 0..<25_100 {
            XCTAssertTrue(fm.createFile(atPath: products.appendingPathComponent("unit-\(entry)").path, contents: Data("x".utf8)))
        }
        let report = await cleaner().scan(exclusions: exclusions(keeping: [.developer]))
        XCTAssertEqual(offHomeRows(report.categories.flatMap(\.items)).count, 1)
        XCTAssertFalse(report.isPartial)
    }

    // MARK: - What a clean may touch

    func testOnlyADeveloperRowThatIsAListedFolderMayBeCleanedOffTheHomeVolume() {
        XCTAssertTrue(DiskCleaner.otherVolumePathIsCleanable(category: .developer, isOffHomeDerivedData: true))
        XCTAssertFalse(DiskCleaner.otherVolumePathIsCleanable(category: .developer, isOffHomeDerivedData: false))
        XCTAssertFalse(DiskCleaner.otherVolumePathIsCleanable(category: .userCaches, isOffHomeDerivedData: true))
        let elsewhere = URL(fileURLWithPath: "/Volumes/External/Excluded/Xcode/DerivedData", isDirectory: true)
        XCTAssertFalse(cleaner().isSafeToDelete(url: elsewhere, category: .developer),
                       "a path on another volume that this cleaner did not list")
    }

    func testAListedProjectGoesToTheTrash() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let cleaner = cleaner()
        var row = try XCTUnwrap(developerRows(cleaner).first)
        XCTAssertTrue(cleaner.isSafeToDelete(url: project, category: .developer))
        row.isSelected = true
        let result = await cleaner.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [project])
        XCTAssertEqual(result.itemsRemoved, 1)
    }

    func testAListedStagedRootGoesToTheTrash() async throws {
        let root = try stagedRoot("j7-ios", under: staged)
        let cleaner = cleaner(xcodeNames: false)
        var row = try XCTUnwrap(developerRows(cleaner).first)
        XCTAssertTrue(cleaner.isSafeToDelete(url: root, category: .developer))
        row.isSelected = true
        _ = await cleaner.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [root])
    }

    func testAProjectThatChangedSinceTheScanIsLeftInPlace() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        let cleaner = cleaner()
        var row = try XCTUnwrap(developerRows(cleaner).first)
        row.isSelected = true
        try write(Data("keep".utf8), to: project.appendingPathComponent("notes.txt"))
        XCTAssertFalse(cleaner.isSafeToDelete(url: project, category: .developer))
        let result = await cleaner.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [])
        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertTrue(fm.fileExists(atPath: project.path))
    }

    func testAProjectIsRefusedOnceXcodeNoLongerNamesItsFolder() async throws {
        let project = try builtProject("BotFleet-server-\(DiskCleanerOffHomeDerivedDataTests.nameAlphabet)", under: setting)
        var row = try XCTUnwrap(developerRows(cleaner()).first)
        row.isSelected = true
        let later = cleaner(xcodeNames: false)
        XCTAssertFalse(later.isSafeToDelete(url: project, category: .developer))
        let result = await later.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [])
        XCTAssertTrue(result.errors.contains { $0.hasPrefix("Safety check failed for path: \(project.path)") })
    }

    func testAStagedRootIsRefusedOnceTheStagingFolderIsAnotherOne() async throws {
        let root = try stagedRoot("j7-ios", under: staged)
        var row = try XCTUnwrap(developerRows(cleaner(xcodeNames: false)).first)
        row.isSelected = true
        let later = cleaner(xcodeNames: false, staging: try folder(base.appendingPathComponent("mm-11", isDirectory: true)))
        XCTAssertFalse(later.isSafeToDelete(url: root, category: .developer))
        _ = await later.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [])
    }

    // MARK: - Z Code's model-io logs

    private func modelIOLog(in folder: String = ".zcode/cli/rollout",
                            name: String = "model-io-\(DiskCleanerOffHomeDerivedDataTests.session).jsonl",
                            written secondsAgo: TimeInterval) throws -> URL {
        let log = home.appendingPathComponent(folder, isDirectory: true).appendingPathComponent(name)
        try write(Data(repeating: 0x5A, count: 3 * 1024 * 1024), to: log)
        try fm.setAttributes([.modificationDate: Date().addingTimeInterval(-secondsAgo)], ofItemAtPath: log.path)
        return log
    }

    private func modelIORows(_ cleaner: DiskCleaner) -> [CleanItem] {
        cleaner.scanAIArtifacts().filter { $0.title.hasPrefix("Z Code model-io Log") }
    }

    func testAModelIOLogQuietForAnHourIsListedOffByDefault() throws {
        let log = try modelIOLog(written: 2 * 3600)
        let row = try XCTUnwrap(modelIORows(cleaner()).first)
        XCTAssertEqual(row.url, log)
        XCTAssertEqual(row.title, "Z Code model-io Log (312eef5a)")
        XCTAssertEqual(row.subtitle, "~/.zcode/cli/rollout/model-io-\(DiskCleanerOffHomeDerivedDataTests.session).jsonl")
        XCTAssertEqual(row.category, .aiArtifacts)
        XCTAssertEqual(row.bytes, 3 * 1024 * 1024)
        XCTAssertEqual(row.fileCount, 1)
        XCTAssertEqual(row.isSelected, false)
        XCTAssertEqual(row.detail,
                       "A recording Z Code kept of one chat's model requests and responses;\u{00A0} the chat's history is stored elsewhere.\u{00A0} Listed once it has been idle an hour")
    }

    func testAModelIOLogAChatIsStillWritingIsNotListed() throws {
        _ = try modelIOLog(written: 30 * 60)
        XCTAssertTrue(modelIORows(cleaner()).isEmpty)
    }

    func testBothOfZCodesLogFoldersAreListed() throws {
        let rollout = try modelIOLog(written: 2 * 3600)
        let debug = try modelIOLog(in: ".zcode/cli/debug", written: 3 * 3600)
        XCTAssertEqual(modelIORows(cleaner()).map { $0.url.path }.sorted(), [debug.path, rollout.path].sorted())
    }

    func testOnlyZCodesOwnLogsAreListed() throws {
        let session = DiskCleanerOffHomeDerivedDataTests.session
        for name in ["session-\(session).jsonl", "model-io-.jsonl", "model-io-\(session).jsonl.bak"] {
            _ = try modelIOLog(name: name, written: 2 * 3600)
        }
        _ = try modelIOLog(in: ".zcode/cli/rollout/archive", written: 2 * 3600)
        _ = try modelIOLog(in: "Downloads", written: 2 * 3600)
        let real = try modelIOLog(written: 2 * 3600)
        // A link wearing the name is not the file.
        try fm.moveItem(at: real, to: home.appendingPathComponent("moved.jsonl"))
        try fm.createSymbolicLink(at: real, withDestinationURL: home.appendingPathComponent("moved.jsonl"))
        XCTAssertTrue(modelIORows(cleaner()).isEmpty)
    }

    func testOnlyAListedLogIsSafeToClean() throws {
        let log = try modelIOLog(written: 2 * 3600)
        let elsewhere = try modelIOLog(in: "Downloads", written: 2 * 3600)
        let cleaner = cleaner()
        XCTAssertTrue(cleaner.isSafeToDelete(url: log, category: .aiArtifacts))
        XCTAssertFalse(cleaner.isSafeToDelete(url: elsewhere, category: .aiArtifacts),
                       "the name alone, outside Z Code's two folders")
    }

    func testAnIdleLogGoesToTheTrash() async throws {
        let log = try modelIOLog(written: 2 * 3600)
        var row = try XCTUnwrap(modelIORows(cleaner()).first)
        row.isSelected = true
        let result = await cleaner().clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [log])
        XCTAssertEqual(result.itemsRemoved, 1)
    }

    func testALogZCodeWroteToSinceTheScanIsLeftInPlace() async throws {
        let log = try modelIOLog(written: 2 * 3600)
        let cleaner = cleaner()
        var row = try XCTUnwrap(modelIORows(cleaner).first)
        row.isSelected = true
        try fm.setAttributes([.modificationDate: Date()], ofItemAtPath: log.path)
        let result = await cleaner.clean(items: [row], createSnapshot: false, exclusions: CleanerExclusions())
        XCTAssertEqual(trashed, [])
        XCTAssertTrue(result.errors.contains { $0.hasPrefix("Skipped Z Code model-io Log") })
        XCTAssertTrue(fm.fileExists(atPath: log.path))
    }
}
