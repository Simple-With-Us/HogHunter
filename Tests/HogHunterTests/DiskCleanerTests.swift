import XCTest
@testable import HogHunter

final class DiskCleanerTests: XCTestCase {
    var cleaner: DiskCleaner!
    var tempDirectory: URL!

    override func setUp() {
        super.setUp()
        cleaner = DiskCleaner()
        tempDirectory = FileManager.default.temporaryDirectory.appendingPathComponent("HogHunterTest_\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
    }

    override func tearDown() {
        if let tempDirectory {
            try? FileManager.default.removeItem(at: tempDirectory)
        }
        super.tearDown()
    }

    func testSharedVendorFoldersAreNotOrphans() {
        for name in ["Google", "Mozilla", "Microsoft", "MobileSync", "CrashReporter", "  google  "] {
            XCTAssertTrue(DiskCleaner.isSharedVendorContainer(name), name)
        }
        XCTAssertFalse(DiskCleaner.isSharedVendorContainer("com.removed.App"))
        XCTAssertFalse(DiskCleaner.isSharedVendorContainer("SomeUninstalledApp"))
        XCTAssertTrue(DiskCleaner.holdsInstalledProduct(
            childNames: ["Chrome"],
            knownBundleIds: ["com.google.chrome"],
            knownNames: ["chrome", "google chrome"]
        ))
        // Vendor/product layout: JetBrains/IntelliJIdea2024.2 and
        // BraveSoftware/Brave-Browser must match after normalization.
        XCTAssertTrue(DiskCleaner.holdsInstalledProduct(
            childNames: ["IntelliJIdea2024.2"],
            knownBundleIds: ["com.jetbrains.intellij"],
            knownNames: ["intellij", "intellij idea"]
        ))
        XCTAssertTrue(DiskCleaner.holdsInstalledProduct(
            childNames: ["Brave-Browser"],
            knownBundleIds: ["com.brave.Browser"],
            knownNames: ["browser", "brave browser"]
        ))
        XCTAssertFalse(DiskCleaner.holdsInstalledProduct(
            childNames: ["OldProduct"],
            knownBundleIds: ["com.google.chrome"],
            knownNames: ["chrome"]
        ))
    }

    func testScanOrphanedDataSkipsVendorAndInstalledProductFolders() {
        // The two `continue` guards in the Application Support scan must be
        // consulted by the scan itself, not just correct in isolation:
        // deleting either one reintroduces the data-loss path from issue #67.
        let fm = FileManager.default
        func makeAppSupportFolder(_ name: String, child: String) {
            let dir = tempDirectory
                .appendingPathComponent("Library/Application Support/\(name)/\(child)", isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? "x".write(to: dir.appendingPathComponent("data.bin"), atomically: true, encoding: .utf8)
        }
        makeAppSupportFolder("Google", child: "Chrome")
        makeAppSupportFolder("JetBrains", child: "IntelliJIdea2024.2")
        makeAppSupportFolder("DefinitelyRemovedApp", child: "OldData")

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let apps = [StorageScanner.InstalledApp(bundleId: "com.jetbrains.intellij",
                                                name: "IntelliJ IDEA",
                                                url: nil,
                                                groupContainers: [])]
        let titles = Set(cleaner.scanOrphanedData(installedApps: apps).map(\.title))
        XCTAssertFalse(titles.contains("Google"), "shared vendor folder must not be listed as an orphan")
        XCTAssertFalse(titles.contains("JetBrains"), "folder holding an installed product must not be listed as an orphan")
        XCTAssertTrue(titles.contains("DefinitelyRemovedApp"), "genuinely removed app leftovers must still surface")
    }

    func testIsSafeToDeleteUsesInjectedHome() {
        // Without routing isSafeToDelete through userHomeURL, scan-and-clean
        // under an injected temp home rejects every orphan (allowlist is the
        // real home) and verification for issue #67 can pass vacuously.
        // The temp folder name still contains "HogHunter" so a naive substring
        // HogHunter path guard would also fail this test — path protection must
        // key off real namespaces, not any occurrence of the product name.
        let fm = FileManager.default
        let orphan = tempDirectory
            .appendingPathComponent("Library/Application Support/DefinitelyRemovedApp", isDirectory: true)
        try? fm.createDirectory(at: orphan, withIntermediateDirectories: true)
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertTrue(
            cleaner.isSafeToDelete(url: orphan, category: .orphanedData),
            "orphan under injected home must pass the orphan allowlist"
        )
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: tempDirectory, category: .orphanedData),
            "injected home itself must stay prohibited"
        )
        XCTAssertFalse(
            cleaner.isSafeToDelete(
                url: tempDirectory.appendingPathComponent("Library", isDirectory: true),
                category: .orphanedData
            ),
            "injected Library itself must stay prohibited"
        )
        // Real Hog Hunter namespaces under the injected home stay protected.
        let protected = tempDirectory
            .appendingPathComponent("Library/Application Support/HogHunter", isDirectory: true)
        try? fm.createDirectory(at: protected, withIntermediateDirectories: true)
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: protected, category: .orphanedData),
            "Application Support/HogHunter under injected home must stay protected"
        )
    }

    // MARK: - Category Metadata Tests

    func testCategoryMetadata() {
        for category in CleanCategory.allCases {
            XCTAssertFalse(category.id.isEmpty)
            XCTAssertFalse(category.title.isEmpty)
            XCTAssertFalse(category.description.isEmpty)
            XCTAssertFalse(category.icon.isEmpty)
            XCTAssertGreaterThanOrEqual(category.sortOrder, 0)
        }

        // Verify default selections match safety expectations
        XCTAssertTrue(CleanCategory.userCaches.defaultSelected)
        XCTAssertTrue(CleanCategory.logsAndDiagnostics.defaultSelected)
        XCTAssertTrue(CleanCategory.trash.defaultSelected)
        XCTAssertTrue(CleanCategory.developer.defaultSelected)
        XCTAssertTrue(CleanCategory.orphanedData.defaultSelected)
        XCTAssertFalse(CleanCategory.aiArtifacts.defaultSelected, "AI agent artifacts must require explicit user review")
        XCTAssertFalse(CleanCategory.localAIModels.defaultSelected, "Local AI models must require explicit user review")
        XCTAssertFalse(CleanCategory.largeAndOldFiles.defaultSelected, "Large & old user files must never be selected by default")
        XCTAssertFalse(CleanCategory.apfsSnapshots.defaultSelected, "APFS local snapshots must require explicit user review")
        XCTAssertTrue(CleanCategory.staleBackups.defaultSelected, "Stale tool-made backups clean through Trash plus snapshot")
    }

    func testCleanTiers() {
        // Standard tier must only include safe reversible categories
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.userCaches))
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.logsAndDiagnostics))
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.trash))
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.developer))
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.apfsSnapshots))
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.staleBackups))
        XCTAssertFalse(CleanTier.standard.isCategoryIncluded(.orphanedData))
        // AI agent artifacts are standard-tier: the scan gates every item by
        // age, rotation, or archival, and pre-selects only abandoned update
        // packages, so both a standard clean and the regimen can reach them.
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.aiArtifacts))
        XCTAssertFalse(CleanTier.standard.isCategoryIncluded(.localAIModels))
        XCTAssertFalse(CleanTier.standard.isCategoryIncluded(.largeAndOldFiles))

        // Extreme tier must include all categories
        for cat in CleanCategory.allCases {
            XCTAssertTrue(CleanTier.extreme.isCategoryIncluded(cat))
        }

        XCTAssertEqual(CleanTier.standard.badge, "Reversible")
        XCTAssertEqual(CleanTier.extreme.badge, "Review First")
    }

    func testStaleBackupsListsOnlyOldVersionedBackups() throws {
        let fm = FileManager.default
        let storage = tempDirectory
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage", isDirectory: true)
        try fm.createDirectory(at: storage, withIntermediateDirectories: true)
        let live = storage.appendingPathComponent("state.vscdb")
        let old = storage.appendingPathComponent("state.vscdb.bak-old")
        let fresh = storage.appendingPathComponent("state.vscdb.bak-fresh")
        let other = storage.appendingPathComponent("notes.txt")
        for url in [live, old, fresh, other] {
            try Data(repeating: 0x41, count: 1024).write(to: url)
        }
        let eightDaysAgo = Date().addingTimeInterval(-8 * 24 * 3600)
        try fm.setAttributes([.modificationDate: eightDaysAgo], ofItemAtPath: old.path)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let items = cleaner.scanStaleBackups()
        XCTAssertEqual(items.map(\.title), ["state.vscdb.bak-old"])
        XCTAssertEqual(items.first?.category, .staleBackups)
    }

    func testStaleBackupsSafetyGuardsTheLiveDatabase() {
        let home = NSHomeDirectory()
        let dir = URL(fileURLWithPath: home + "/Library/Application Support/Cursor/User/globalStorage", isDirectory: true)
        let bak = URL(fileURLWithPath: home + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb.bak-old")
        let live = URL(fileURLWithPath: home + "/Library/Application Support/Cursor/User/globalStorage/state.vscdb")
        XCTAssertTrue(cleaner.isSafeToDelete(url: bak, category: .staleBackups))
        XCTAssertFalse(cleaner.isSafeToDelete(url: live, category: .staleBackups), "the live database is never listed nor touched")
        XCTAssertFalse(cleaner.isSafeToDelete(url: dir, category: .staleBackups), "the folder itself is never the item")
    }

    func testRollbackGracePeriodHoldsFreshCopies() throws {
        let fm = FileManager.default
        let apps = tempDirectory.appendingPathComponent("apps", isDirectory: true)
        let fresh = apps.appendingPathComponent(".botfleet-server.node_modules.rollback-fresh", isDirectory: true)
        let moved = apps.appendingPathComponent(".botfleet-server.node_modules.rollback-moved", isDirectory: true)
        for dir in [fresh, moved] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(repeating: 0x41, count: 1024).write(to: dir.appendingPathComponent("package.json"))
        }
        let eightDaysAgo = Date().addingTimeInterval(-8 * 24 * 3600)
        try fm.setAttributes([.modificationDate: eightDaysAgo], ofItemAtPath: moved.appendingPathComponent("package.json").path)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let titles = cleaner.scanAIArtifacts().map(\.title)
        XCTAssertFalse(titles.contains(".botfleet-server.node_modules.rollback-fresh"), "a fresh rollback may still be needed")
        // The moved copy holds eight-day-old files, but the directory itself
        // was just created (ctime is now), so it still gets its grace day.  A
        // copy old enough to list cannot be fabricated without waiting out the
        // clock; the listing path is covered by the vacuum rule's mocked-clock
        // test in test-hoghunter-clean.py.
        XCTAssertFalse(titles.contains(".botfleet-server.node_modules.rollback-moved"))
        XCTAssertTrue(DiskCleaner.directoryMovedWithin(moved, within: 24 * 3600))
    }

    // MARK: - Safety Guard Tests

    func testIsSafeToDeleteDisallowsRootAndCriticalPaths() {
        let home = NSHomeDirectory()
        let criticalPaths = [
            "/",
            "/System",
            "/Library",
            "/Applications",
            "/usr",
            "/bin",
            "/sbin",
            "/Users",
            home,
            "\(home)/Library",
            "\(home)/Desktop",
            "\(home)/Documents",
            "\(home)/Downloads",
            "\(home)/Code",
            "\(home)/apps"
        ]

        for path in criticalPaths {
            let url = URL(fileURLWithPath: path)
            for category in CleanCategory.allCases {
                // Root and other critical paths stay denied for every category,
                // including apfsSnapshots.  Thinning hardcodes the mount inside
                // SnapshotSafety; isSafeToDelete must never widen "/" into a
                // pass-through for a future caller that trashes the CleanItem URL.
                XCTAssertFalse(
                    cleaner.isSafeToDelete(url: url, category: category),
                    "Path \(path) must NOT be safe to delete under \(category)"
                )
            }
        }
    }

    /// APFS snapshot rows use synthetic `/.snapshots/<name>` URLs.  Root and
    /// foreign volumes stay denied; only the synthetic snapshot path passes.
    func testAPFSSnapshotSafetyAcceptsOnlySyntheticSnapshotPaths() {
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: URL(fileURLWithPath: "/"), category: .apfsSnapshots),
            "startup volume root must stay denied"
        )
        for volume in ["/Volumes/Backup", "/Volumes/External"] {
            XCTAssertFalse(
                cleaner.isSafeToDelete(url: URL(fileURLWithPath: volume), category: .apfsSnapshots),
                "a thin must never be redirected at \(volume)"
            )
        }
        let synthetic = URL(fileURLWithPath: "/.snapshots/com.apple.TimeMachine.2026-10-05-062128.local")
        XCTAssertTrue(
            cleaner.isSafeToDelete(url: synthetic, category: .apfsSnapshots),
            "synthetic snapshot URLs are the only apfsSnapshots allowlist entries"
        )
    }

    func testIsSafeToDeleteDisallowsHogHunterPaths() {
        let home = NSHomeDirectory()
        let hogHunterPaths = [
            "\(home)/Library/Caches/com.simplewithus.hoghunter.macos",
            "\(home)/Library/Caches/com.jayservices.HogHunter",
            "\(home)/Library/Application Support/HogHunter",
            "\(home)/Library/Logs/HogHunter"
        ]

        for path in hogHunterPaths {
            let url = URL(fileURLWithPath: path)
            for category in CleanCategory.allCases {
                XCTAssertFalse(
                    cleaner.isSafeToDelete(url: url, category: category),
                    "Hog Hunter path \(path) must be protected from deletion"
                )
            }
        }
    }

    func testIsSafeToDeleteDisallowsGitDirectories() {
        let home = NSHomeDirectory()
        let gitPaths = [
            "\(home)/Downloads/some-repo/.git",
            "\(home)/Documents/project/.git/HEAD",
            "\(home)/Desktop/code/.git/objects"
        ]

        for path in gitPaths {
            let url = URL(fileURLWithPath: path)
            XCTAssertFalse(
                cleaner.isSafeToDelete(url: url, category: .largeAndOldFiles),
                "Git internal paths must be strictly protected"
            )
        }
    }

    func testIsSafeToDeleteDisallowsSecretPaths() {
        let home = NSHomeDirectory()
        let secretPaths = [
            "\(home)/.secrets/global-api-keys",
            "\(home)/Downloads/.secrets/keys.env",
            "\(home)/Desktop/repo/.secrets"
        ]

        for path in secretPaths {
            let url = URL(fileURLWithPath: path)
            for category in CleanCategory.allCases {
                XCTAssertFalse(
                    cleaner.isSafeToDelete(url: url, category: category),
                    "Secret paths must never be deleted under any category"
                )
            }
        }
    }

    func testIsSafeToDeleteAllowsValidAIArtifacts() {
        let home = NSHomeDirectory()
        let validPaths = [
            "\(home)/.gemini/antigravity/brain/0d14348f-2810-4924-a793-4acc9417a8e1",
            "\(home)/.grok/sessions/session-1234",
            "\(home)/.codex/archived_sessions/old-session.jsonl",
            "\(home)/.BotFleet.update-60793-1790"
        ]

        for path in validPaths {
            let url = URL(fileURLWithPath: path)
            XCTAssertTrue(
                cleaner.isSafeToDelete(url: url, category: .aiArtifacts),
                "Valid AI artifact \(path) should be permitted for extreme clean"
            )
        }
    }

    func testIsSafeToDeleteAllowsStaleMiniMaxRuntimeState() {
        let home = NSHomeDirectory()
        let validPaths = [
            "\(home)/.minimax/v2/sessions/2026/10/22",
            "\(home)/.minimax/v2/workspaces/5d6c73ab0aa551369128141d4b49f0b1a70af5c70b0ba48ebff90f98d95e2759"
        ]
        for path in validPaths {
            XCTAssertTrue(
                cleaner.isSafeToDelete(url: URL(fileURLWithPath: path), category: .aiArtifacts),
                "Stale MiniMax runtime state should be permitted under the AI artifacts category: \(path)"
            )
        }
        // The runtime's own database is not session state and must survive.
        let database = URL(fileURLWithPath: "\(home)/.minimax/v2/sqlite/runtime-state.sqlite")
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: database, category: .aiArtifacts),
            "The MiniMax runtime database must never be deleted"
        )
    }

    func testScanAIArtifactsOffersOnlyStaleMiniMaxRuntimeState() {
        let fm = FileManager.default
        guard let home = tempDirectory else { return XCTFail("no temporary home") }
        let cleaner = DiskCleaner(homeDirectory: home)
        let staleDay = home.appendingPathComponent(".minimax/v2/sessions/2026/10/22")
        let staleWorkspace = home.appendingPathComponent(".minimax/v2/workspaces/abcdef0123456789")
        let freshDay = home.appendingPathComponent(".minimax/v2/sessions/2026/11/22")
        for dir in [staleDay, staleWorkspace, freshDay] {
            try! fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try! "payload".write(to: dir.appendingPathComponent("state.bin"), atomically: true, encoding: .utf8)
        }
        // Set the age after the payload lands, and age the payload with the
        // folder: the scan gates on the newest write anywhere in the tree,
        // so a fresh payload inside an aged folder would read as live.
        let old = Date().addingTimeInterval(-21 * 24 * 3600)
        for dir in [staleDay, staleWorkspace] {
            try! fm.setAttributes([.modificationDate: old], ofItemAtPath: dir.appendingPathComponent("state.bin").path)
            try! fm.setAttributes([.modificationDate: old], ofItemAtPath: dir.path)
        }

        let items = cleaner.scanCategory(.aiArtifacts)
        let titles = Set(items.map(\.title))
        // The scan's URLs come from a filesystem enumeration, which hands
        // back the resolved `/private/var/...` form, while the fixtures are
        // built from `temporaryDirectory`'s `/var/...` form.  Standardize
        // both sides before comparing, as the cache scan tests do.
        let paths = Set(items.map { $0.url.standardizedFileURL.path })
        XCTAssertTrue(
            titles.contains("MiniMax Session Day (22)"),
            "a three week old session day should be offered, found: \(titles.sorted())"
        )
        XCTAssertTrue(
            titles.contains("MiniMax Workspace (abcdef01)"),
            "a three week old workspace should be offered, found: \(titles.sorted())"
        )
        XCTAssertTrue(
            paths.contains(staleDay.standardizedFileURL.path),
            "a three week old session day path should be offered, found: \(paths.sorted())"
        )
        XCTAssertTrue(
            paths.contains(staleWorkspace.standardizedFileURL.path),
            "a three week old workspace path should be offered, found: \(paths.sorted())"
        )
        XCTAssertFalse(paths.contains(freshDay.standardizedFileURL.path), "a fresh session day must not be offered")
        for item in items where item.url.path.contains("/.minimax/") {
            XCTAssertEqual(item.category, .aiArtifacts)
            XCTAssertFalse(item.isSelected, "AI artifacts require explicit review")
        }
    }

    func testIsSafeToDeleteAllowsValidCategoryPaths() {
        let home = NSHomeDirectory()

        // Valid User Caches
        let cacheURL = URL(fileURLWithPath: "\(home)/Library/Caches/com.thirdparty.app")
        XCTAssertTrue(cleaner.isSafeToDelete(url: cacheURL, category: .userCaches))

        // Valid Logs
        let logURL = URL(fileURLWithPath: "\(home)/Library/Logs/com.thirdparty.app")
        XCTAssertTrue(cleaner.isSafeToDelete(url: logURL, category: .logsAndDiagnostics))

        // Valid Trash
        let trashURL = URL(fileURLWithPath: "\(home)/.Trash/old-file.txt")
        XCTAssertTrue(cleaner.isSafeToDelete(url: trashURL, category: .trash))

        // Valid Developer
        let derivedURL = URL(fileURLWithPath: "\(home)/Library/Developer/Xcode/DerivedData/MyProject-abcdef")
        XCTAssertTrue(cleaner.isSafeToDelete(url: derivedURL, category: .developer))

        let brewCacheURL = URL(fileURLWithPath: "\(home)/Library/Caches/Homebrew/downloads")
        XCTAssertTrue(cleaner.isSafeToDelete(url: brewCacheURL, category: .developer))

        let orbstackCacheURL = URL(fileURLWithPath: "\(home)/Library/Caches/dev.kdrag0n.MacVirt/data")
        XCTAssertTrue(cleaner.isSafeToDelete(url: orbstackCacheURL, category: .developer))

        let orbstackGroupCacheURL = URL(fileURLWithPath: "\(home)/Library/Group Containers/HUAQ24HBR6.dev.orbstack/Library/Caches/data")
        XCTAssertTrue(cleaner.isSafeToDelete(url: orbstackGroupCacheURL, category: .developer))

        let dockerBuildxURL = URL(fileURLWithPath: "\(home)/.docker/buildx/cache/cache.db")
        XCTAssertTrue(cleaner.isSafeToDelete(url: dockerBuildxURL, category: .developer))

        // Valid Orphaned Data
        let orphanContainerURL = URL(fileURLWithPath: "\(home)/Library/Containers/com.uninstalled.company.app")
        XCTAssertTrue(cleaner.isSafeToDelete(url: orphanContainerURL, category: .orphanedData))

        // Valid Large & Old Files
        let largeFileURL = URL(fileURLWithPath: "\(home)/Downloads/big_installer.iso")
        XCTAssertTrue(cleaner.isSafeToDelete(url: largeFileURL, category: .largeAndOldFiles))
    }

    // MARK: - Directory Stats Tests

    func testDirectoryStatsComputesAccurateSize() throws {
        // Create files in temp directory
        let file1 = tempDirectory.appendingPathComponent("test1.txt")
        let file2 = tempDirectory.appendingPathComponent("test2.txt")
        let subDir = tempDirectory.appendingPathComponent("subfolder")
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)
        let file3 = subDir.appendingPathComponent("test3.txt")

        let content1 = Data(repeating: 0x41, count: 2048) // 2 KB
        let content2 = Data(repeating: 0x42, count: 4096) // 4 KB
        let content3 = Data(repeating: 0x43, count: 8192) // 8 KB

        try content1.write(to: file1)
        try content2.write(to: file2)
        try content3.write(to: file3)

        let stats = cleaner.directoryStats(at: tempDirectory)
        XCTAssertEqual(stats.fileCount, 3)
        XCTAssertGreaterThanOrEqual(stats.bytes, 14336) // 2048 + 4096 + 8192
        XCTAssertNotNil(stats.lastModified)
        XCTAssertFalse(stats.isApproximate)
    }

    func testDirectoryStatsFlagsACappedWalkAsApproximate() throws {
        // Ten 1 KB files; a cap of 4 counts 5 files (the file that trips the
        // cap is seen but not sized) and reports a lower bound, flagged.
        for index in 0..<10 {
            try Data(repeating: 0x41, count: 1024).write(to: tempDirectory.appendingPathComponent("file\(index).txt"))
        }

        let full = cleaner.directoryStats(at: tempDirectory)
        XCTAssertFalse(full.isApproximate)
        XCTAssertEqual(full.fileCount, 10)

        let capped = cleaner.directoryStats(at: tempDirectory, fileCap: 4)
        XCTAssertTrue(capped.isApproximate)
        XCTAssertLessThan(capped.bytes, full.bytes)
    }

    // MARK: - Formatting & Report Tests

    func testCleanResultFormatting() {
        let result = CleanResult(
            bytesReclaimed: 1_500_000_000,
            itemsRemoved: 42,
            errors: [],
            cleanedAt: Date()
        )

        XCTAssertEqual(result.formattedBytesReclaimed, "1.4 GB")
        XCTAssertEqual(result.itemsRemoved, 42)
        XCTAssertTrue(result.errors.isEmpty)
    }

    func testCleanDeletesNothingWhenTheSnapshotFails() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("hoghunter-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: file)

        let home = NSHomeDirectory()
        let caches = URL(fileURLWithPath: home + "/Library/Caches/HogHunterTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: caches) }
        let cacheFile = caches.appendingPathComponent("cache.bin")
        try Data("cache".utf8).write(to: cacheFile)

        let cleaner = DiskCleaner(makeSnapshot: { (false, nil) })
        let item = CleanItem(
            category: .userCaches,
            title: "cache.bin",
            subtitle: cacheFile.path,
            url: cacheFile,
            bytes: 5,
            fileCount: 1,
            lastModified: nil,
            isSelected: true,
            detail: nil
        )
        let result = await cleaner.clean(items: [item], createSnapshot: true)
        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertTrue(result.errors.contains { $0.contains("Nothing was deleted") })
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path))
    }

    // MARK: - APFS / Time Machine Snapshot Category Tests

    func testAPFSSnapshotsCategoryMetadata() {
        let cat = CleanCategory.apfsSnapshots
        XCTAssertEqual(cat.id, "apfsSnapshots")
        XCTAssertEqual(cat.title, "APFS Local Snapshots")
        XCTAssertFalse(cat.description.isEmpty)
        XCTAssertFalse(cat.icon.isEmpty)
        XCTAssertEqual(cat.sortOrder, 8, "Must sort after Large & Old Files")
        XCTAssertFalse(cat.isExtremeOnly, "Snapshot thinning is standard-tier safe")
        XCTAssertFalse(cat.defaultSelected, "APFS local snapshots must require explicit user review")
    }

    func testStandardTierIncludesAPFSSnapshots() {
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(.apfsSnapshots))
        XCTAssertTrue(CleanTier.extreme.isCategoryIncluded(.apfsSnapshots))
    }

    func testParseSnapshotNamesStripsHeaderAndWhitespace() {
        let output = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-10-05-062128.local
        com.apple.TimeMachine.2026-10-04-180002.local

        \t  com.apple.TimeMachine.2026-10-03-221044.local

        """
        let names = SnapshotSafety.parseSnapshotNames(output)
        XCTAssertEqual(names, [
            "com.apple.TimeMachine.2026-10-05-062128.local",
            "com.apple.TimeMachine.2026-10-04-180002.local",
            "com.apple.TimeMachine.2026-10-03-221044.local"
        ])
    }

    func testParseSnapshotNamesToleratesBareInput() {
        XCTAssertEqual(SnapshotSafety.parseSnapshotNames(""), [])
        XCTAssertEqual(SnapshotSafety.parseSnapshotNames("only.one.local"), ["only.one.local"])
    }

    func testScanAPFSSnapshotsSplitsPurgeableEvenly() {
        // 3 snapshots, 60 GB purgeable → 20 GB per row.  Equal split keeps every
        // row honest about the same ceiling -- the UI never claims more bytes
        // than APFS would hand back.
        let cleaner = DiskCleaner(
            listSnapshots: { _ in [
                "com.apple.TimeMachine.2026-10-05-062128.local",
                "com.apple.TimeMachine.2026-10-04-180002.local",
                "com.apple.TimeMachine.2026-10-03-221044.local"
            ] },
            purgeableProvider: { _ in 60 * 1024 * 1024 * 1024 }
        )
        let items = cleaner.scanAPFSSnapshots()
        XCTAssertEqual(items.count, 3)
        XCTAssertTrue(items.allSatisfy { $0.category == .apfsSnapshots })
        XCTAssertTrue(items.allSatisfy { !$0.isSelected }, "APFS snapshots require explicit review")
        XCTAssertEqual(items.map(\.bytes), Array(repeating: 20 * 1024 * 1024 * 1024 as UInt64, count: 3))
        XCTAssertEqual(items.first?.title, "com.apple.TimeMachine.2026-10-05-062128.local")
        XCTAssertEqual(items.first?.subtitle, "Time Machine Local Snapshot")
        XCTAssertTrue(items.first?.url.path.hasPrefix("/.snapshots/") ?? false)
    }

    func testScanAPFSSnapshotsFallsBackToAggregateWhenListFails() {
        // nil return means the tmutil call could not start (or the runner is a
        // stub that could not, captured in tests).  A single placeholder row
        // carrying the full purgeable figure keeps the clean actionable.
        let cleaner = DiskCleaner(
            listSnapshots: { _ in nil },
            purgeableProvider: { _ in 47 * 1024 * 1024 * 1024 }
        )
        let items = cleaner.scanAPFSSnapshots()
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first?.bytes, 47 * 1024 * 1024 * 1024)
        XCTAssertEqual(items.first?.title, "Local Time Machine Snapshots")
        XCTAssertFalse(items.first?.isSelected ?? true)
    }

    func testScanAPFSSnapshotsReturnsEmptyWhenNoSnapshotsAndNoPurgeable() {
        let cleaner = DiskCleaner(
            listSnapshots: { _ in [] },
            purgeableProvider: { _ in 0 }
        )
        XCTAssertTrue(cleaner.scanAPFSSnapshots().isEmpty)
    }

    func testIsSafeToDeleteAcceptsSnapshotPathsForAPFSSnapshots() {
        let cleaner = DiskCleaner()
        let url = URL(fileURLWithPath: "/.snapshots/com.apple.TimeMachine.2026-10-05-062128.local")
        XCTAssertTrue(cleaner.isSafeToDelete(url: url, category: .apfsSnapshots))
    }

    func testIsSafeToDeleteRejectsOtherMountsForAPFSSnapshots() {
        let cleaner = DiskCleaner()
        XCTAssertFalse(cleaner.isSafeToDelete(url: URL(fileURLWithPath: "/Volumes/External"), category: .apfsSnapshots))
        XCTAssertFalse(cleaner.isSafeToDelete(url: URL(fileURLWithPath: NSHomeDirectory()), category: .apfsSnapshots))
        XCTAssertFalse(cleaner.isSafeToDelete(url: URL(fileURLWithPath: "/"), category: .apfsSnapshots))
    }

    // MARK: - Developer Target Tests

    func testSimulatorDevicesAndCoreDeviceAreAllowedDevelopers() {
        let home = NSHomeDirectory()
        let validPaths = [
            "\(home)/Library/Developer/CoreSimulator/Devices/ABCD1234-DEAD-BEEF-0000-000000000000",
            "\(home)/Library/Developer/CoreDevice/iOS 17.0"
        ]
        for path in validPaths {
            XCTAssertTrue(
                cleaner.isSafeToDelete(url: URL(fileURLWithPath: path), category: .developer),
                "Developer path \(path) must be permitted now that CoreSimulator/Devices and CoreDevice are inventoried"
            )
        }
    }

    func testSimulatorAndCoreDeviceItemsAreUnselectedByDefault() {
        // Opt-in only: other users may actively develop for iOS.  An auto-clean
        // would force a full re-download of every simulator runtime next launch.
        XCTAssertTrue(CleanCategory.developer.defaultSelected, "Developer category stays default-selected; only Simulator/CoreDevice rows are opt-in")
        let developer = cleaner.scanDeveloper()
        for item in developer where item.title.hasPrefix("iOS Simulator Devices") || item.title.hasPrefix("iOS 27 Simulator Device") || item.title == "Xcode Connected-Device Support" {
            XCTAssertFalse(item.isSelected, "Simulator/CoreDevice items must require explicit opt-in")
            XCTAssertEqual(item.category, .developer)
            XCTAssertGreaterThan(item.bytes, 0)
        }
        // Existing selected-by-default developer targets must stay selected.
        for item in developer where item.title == "Xcode DerivedData" {
            XCTAssertTrue(item.isSelected)
        }
    }

    func testCodingPlatformCachesScanOnlyAsDeveloperJunk() throws {
        let targets: [(String, String)] = [
            ("Cursor Cache", "com.todesktop.230313mzl4w4u92"),
            ("Cursor Update Cache", "com.todesktop.230313mzl4w4u92.ShipIt"),
            ("Cursor Compile Cache", "cursor-compile-cache"),
            ("Visual Studio Code Cache", "Code"),
            ("Claude Desktop Cache", "com.anthropic.claudefordesktop"),
            ("Claude CLI Cache", "claude-cli-nodejs"),
            ("Codex Cache", "Codex"),
            ("Antigravity Cache", "com.google.antigravity"),
            ("OpenCode Cache", "ai.opencode.desktop"),
            ("Kimi Code Cache", "kimi-code"),
            ("Clutch Cache", "codes.clutch.macos"),
            ("BotFleet Cache", "app.botfleet.control.macos"),
            ("SwiftPM Cache", "org.swift.swiftpm"),
            ("Deno Cache", "deno"),
            ("Node Headers Cache", "node-gyp"),
            ("Puppeteer Cache", "puppeteer")
        ]
        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: caches, withIntermediateDirectories: true)
        for (_, cacheName) in targets {
            let cache = caches.appendingPathComponent(cacheName, isDirectory: true)
            try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
            try Data("rebuildable cache".utf8).write(to: cache.appendingPathComponent("cache.bin"))
        }
        let ordinary = caches.appendingPathComponent("com.example.notes", isDirectory: true)
        try FileManager.default.createDirectory(at: ordinary, withIntermediateDirectories: true)
        try Data("ordinary app cache".utf8).write(to: ordinary.appendingPathComponent("cache.bin"))

        let testCleaner = DiskCleaner(homeDirectory: tempDirectory)
        let userItems = testCleaner.scanUserCaches()
        let developerItems = testCleaner.scanDeveloper()
        let userPaths = Set(userItems.map { $0.url.standardizedFileURL.path })
        let developerPaths = developerItems.map { $0.url.standardizedFileURL.path }

        for (title, cacheName) in targets {
            let cache = caches.appendingPathComponent(cacheName, isDirectory: true)
            XCTAssertFalse(userPaths.contains(cache.standardizedFileURL.path), "\(cacheName) must not appear in User Caches")
            XCTAssertEqual(developerPaths.filter { $0 == cache.standardizedFileURL.path }.count, 1, "\(cacheName) must appear once in Developer Junk")
            let item = try XCTUnwrap(developerItems.first { $0.url.standardizedFileURL == cache.standardizedFileURL })
            XCTAssertEqual(item.category, .developer)
            XCTAssertEqual(item.title, title)
            let highChurn = DiskCleaner.highChurnCacheIdentifiers.contains { cacheName.lowercased().contains($0.pattern) }
            XCTAssertEqual(item.isSelected, !highChurn && CleanCategory.developer.defaultSelected)
            XCTAssertTrue(testCleaner.isSafeToDelete(url: cache, category: .developer))
        }
        XCTAssertTrue(userPaths.contains(ordinary.standardizedFileURL.path), "ordinary app caches remain User Caches")
        XCTAssertFalse(developerPaths.contains(ordinary.standardizedFileURL.path))
        XCTAssertTrue(testCleaner.isSafeToDelete(url: ordinary, category: .userCaches))
    }


    /// Debug builds live on the internal disk to keep test hosts off a removable
    /// volume.  The name holds "HogHunter", which the user-cache scan skips, so the
    /// developer scan has to list them or the Disk Cleaner could never free them.
    func testTheDeveloperScanOffersHogHunterDebugBuilds() async throws {
        let builds = tempDirectory.appendingPathComponent("Library/Caches/HogHunterDerivedData/lane-aaaa", isDirectory: true)
        try FileManager.default.createDirectory(at: builds, withIntermediateDirectories: true)
        try "dummy payload data".write(to: builds.appendingPathComponent("data.bin"), atomically: true, encoding: .utf8)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertFalse(cleaner.scanUserCaches().contains { $0.url.path.hasSuffix("HogHunterDerivedData") })
        let item = try XCTUnwrap(cleaner.scanDeveloper().first { $0.title == "Hog Hunter Debug Builds" })
        XCTAssertFalse(item.isSelected, "This row covers every lane, including a busy one")

        let result = await cleaner.clean(items: [item], createSnapshot: false)
        XCTAssertEqual(result.errors, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: builds.path))
    }

    /// A lane the size of a real one: more entries than the bounded marker walk reads.
    private func makeDebugBuildsLane(_ name: String, markerIn folder: String?) throws -> URL {
        let fm = FileManager.default
        let lane = tempDirectory.appendingPathComponent("Library/Caches/HogHunterDerivedData/\(name)", isDirectory: true)
        let index = lane.appendingPathComponent("A.noindex", isDirectory: true)
        try fm.createDirectory(at: index, withIntermediateDirectories: true)
        for entry in 0..<2_500 {
            XCTAssertTrue(fm.createFile(atPath: index.appendingPathComponent("unit-\(entry)").path, contents: Data("x".utf8)))
        }
        if let folder {
            let holder = lane.appendingPathComponent(folder, isDirectory: true)
            try fm.createDirectory(at: holder, withIntermediateDirectories: true)
            XCTAssertTrue(fm.createFile(atPath: holder.appendingPathComponent(KeepSentinel.fileName).path, contents: Data()))
        }
        return lane
    }

    func testAMarkedDebugBuildsLaneIsNeverRemovedHoweverBigTheTree() async throws {
        let deep = try makeDebugBuildsLane("lane-deep", markerIn: "Z/Y/X/W/V/U/T/S")
        let top = try makeDebugBuildsLane("lane-top", markerIn: ".")
        let plain = try makeDebugBuildsLane("lane-plain", markerIn: nil)
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertFalse(KeepSentinel.containsMarker(url: deep), "the bounded walk cannot see this marker")

        let items = cleaner.scanDeveloper().filter { $0.title == "Hog Hunter Debug Builds" }
        XCTAssertEqual(Set(items.map { $0.url.lastPathComponent }), ["lane-deep", "lane-top", "lane-plain"])
        XCTAssertFalse(items.contains(where: \.isSelected))
        XCTAssertFalse(cleaner.isSafeToDelete(url: deep, category: .developer))
        XCTAssertFalse(cleaner.isSafeToDelete(url: top, category: .developer))
        XCTAssertTrue(cleaner.isSafeToDelete(url: plain, category: .developer))

        _ = await cleaner.clean(items: items, createSnapshot: false)
        let fm = FileManager.default
        XCTAssertTrue(fm.fileExists(atPath: deep.path), "a marked lane stays")
        XCTAssertTrue(fm.fileExists(atPath: top.path), "a marked lane stays")
        XCTAssertFalse(fm.fileExists(atPath: plain.path), "an unmarked lane still goes")
    }

    func testAMarkerDeepInsideAnOrdinaryCacheTreeIsNeverRemoved() async throws {
        // The bounded scan walk cannot see a marker below its depth bound,
        // so the scan may offer the row.  The clean is the last line: it
        // deletes the whole tree, so it must ask the whole-tree question
        // for every tree, not only for Hog Hunter Debug Builds (HH-263).
        let fm = FileManager.default
        let deep = tempDirectory.appendingPathComponent("Library/Caches/DeepCache", isDirectory: true)
        let holder = deep.appendingPathComponent("a/b/c/d/e/f/g/h", isDirectory: true)
        try fm.createDirectory(at: holder, withIntermediateDirectories: true)
        XCTAssertTrue(fm.createFile(atPath: holder.appendingPathComponent(KeepSentinel.fileName).path, contents: Data()))
        try "payload".write(to: deep.appendingPathComponent("data.bin"), atomically: true, encoding: .utf8)
        let plain = tempDirectory.appendingPathComponent("Library/Caches/PlainCache", isDirectory: true)
        try fm.createDirectory(at: plain, withIntermediateDirectories: true)
        try "payload".write(to: plain.appendingPathComponent("data.bin"), atomically: true, encoding: .utf8)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertFalse(KeepSentinel.containsMarker(url: deep), "the bounded walk cannot see this marker")
        XCTAssertFalse(cleaner.isSafeToDelete(url: deep, category: .userCaches),
                       "the clean-time safety check must walk the whole tree")
        XCTAssertTrue(cleaner.isSafeToDelete(url: plain, category: .userCaches))

        let items = cleaner.scanUserCaches().filter { ["DeepCache", "PlainCache"].contains($0.url.lastPathComponent) }
        XCTAssertEqual(Set(items.map { $0.url.lastPathComponent }), ["DeepCache", "PlainCache"])
        _ = await cleaner.clean(items: items, createSnapshot: false)
        XCTAssertTrue(fm.fileExists(atPath: deep.path), "a marked tree stays, marker and all")
        XCTAssertFalse(fm.fileExists(atPath: plain.path), "an unmarked tree still goes")
    }

    func testTheDebugBuildsRootIsNeverCleanedWhole() async throws {
        let lane = try makeDebugBuildsLane("lane-plain", markerIn: nil)
        let root = lane.deletingLastPathComponent()
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertFalse(cleaner.isSafeToDelete(url: root, category: .developer))
        XCTAssertTrue(cleaner.isSafeToDelete(url: lane, category: .developer))
    }

    func testPrimaryIOS27SimulatorPreservationAndSeparateOption() async throws {
        let fm = FileManager.default
        let simBase = tempDirectory.appendingPathComponent("Library/Developer/CoreSimulator/Devices", isDirectory: true)
        let primaryDir = simBase.appendingPathComponent("Device-iOS27-Primary", isDirectory: true)
        let secondaryDir = simBase.appendingPathComponent("Device-iOS27-Secondary", isDirectory: true)
        let oldDir = simBase.appendingPathComponent("Device-iOS26", isDirectory: true)

        try fm.createDirectory(at: primaryDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: secondaryDir, withIntermediateDirectories: true)
        try fm.createDirectory(at: oldDir, withIntermediateDirectories: true)

        let now = Date()
        func writeDevicePlist(dir: URL, name: String, runtime: String, lastUsed: Date) throws {
            let dict: [String: Any] = [
                "UDID": dir.lastPathComponent,
                "name": name,
                "runtime": runtime,
                "lastUsedAt": lastUsed,
                "state": 1
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: dir.appendingPathComponent("device.plist"))
            try "dummy payload data".write(to: dir.appendingPathComponent("data.bin"), atomically: true, encoding: .utf8)
        }

        try writeDevicePlist(dir: primaryDir, name: "Primary iPhone 18", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", lastUsed: now)
        try writeDevicePlist(dir: secondaryDir, name: "Secondary iPhone 17", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-27-0", lastUsed: now.addingTimeInterval(-3600))
        try writeDevicePlist(dir: oldDir, name: "Legacy iPhone 16", runtime: "com.apple.CoreSimulator.SimRuntime.iOS-26-0", lastUsed: now.addingTimeInterval(-7200))

        let testCleaner = DiskCleaner(homeDirectory: tempDirectory)
        let items = testCleaner.scanDeveloper()

        let aggregateItem = items.first { $0.title == "iOS Simulator Devices (Except Default iOS 27)" }
        let primaryItem = items.first { $0.title.hasPrefix("iOS 27 Simulator Device (Primary:") }

        XCTAssertNotNil(aggregateItem, "Aggregate item without default iOS 27 must be present")
        XCTAssertNotNil(primaryItem, "Primary iOS 27 simulator item must be present as separate option")

        guard let aggregateItem, let primaryItem else { return }
        XCTAssertFalse(aggregateItem.isSelected, "Aggregate simulator item must be unselected by default")
        XCTAssertFalse(primaryItem.isSelected, "Primary iOS 27 simulator item must be unselected by default")

        // Clean only the aggregate item: the primary iOS 27 device must survive intact
        let result = await testCleaner.clean(items: [aggregateItem], createSnapshot: false)
        XCTAssertEqual(result.errors, [])
        XCTAssertTrue(fm.fileExists(atPath: primaryDir.path), "Primary iOS 27 device must be preserved when cleaning other simulators")
        XCTAssertFalse(fm.fileExists(atPath: secondaryDir.path), "Secondary device must be removed by aggregate clean")
        XCTAssertFalse(fm.fileExists(atPath: oldDir.path), "Legacy device must be removed by aggregate clean")

        // Clean the primary item specifically: now primary is cleaned as well
        let primaryResult = await testCleaner.clean(items: [primaryItem], createSnapshot: false)
        XCTAssertEqual(primaryResult.errors, [])
        XCTAssertFalse(fm.fileExists(atPath: primaryDir.path), "Primary iOS 27 device must be removed when explicitly chosen")
    }

    // MARK: - Temp Files Category (/tmp)

    /// Model old creation/change/access dates without depending on the owner's
    /// filesystem clock or pretending a newly created fixture is truly old.
    private static func tempFixtureMetadata(_ url: URL) throws -> TempEntryMetadata {
        var info = try TempEntryMetadata.read(url)
        info.latestActivity = info.modified
        return info
    }

    func testTempFilesCategoryMetadata() {
        let cat = CleanCategory.tempFiles
        XCTAssertEqual(cat.id, "tempFiles")
        XCTAssertEqual(cat.title, "Temp Files")
        XCTAssertFalse(cat.description.isEmpty)
        XCTAssertFalse(cat.icon.isEmpty)
        XCTAssertEqual(cat.sortOrder, 9)
        XCTAssertFalse(cat.defaultSelected, "Temp files must require explicit per-item review — /tmp can hold live pipeline staging")
        XCTAssertTrue(CleanTier.standard.isCategoryIncluded(cat), "Temp files belong in the Standard tier (safe, reversible via snapshot + Trash)")
        XCTAssertTrue(CleanTier.extreme.isCategoryIncluded(cat))
    }

    /// Builds a temp-root fixture: stale files/dirs plus every live-fixture
    /// class the scan must exclude.  Returns the injected cleaner and root.
    private func makeTempFixture(worktrees: Set<String> = []) -> (DiskCleaner, URL) {
        let fm = FileManager.default
        let root = tempDirectory.appendingPathComponent("tmproot_\(UUID().uuidString)", isDirectory: true)
        try! fm.createDirectory(at: root, withIntermediateDirectories: true)

        func write(_ name: String, stale: Bool) {
            let url = root.appendingPathComponent(name)
            try! "payload".write(to: url, atomically: true, encoding: .utf8)
            if stale {
                let old = Date().addingTimeInterval(-4 * 24 * 3600)
                try! fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
        }
        func mkdir(_ name: String, stale: Bool, nestedStale: Bool? = nil) -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try! fm.createDirectory(at: url, withIntermediateDirectories: true)
            let inner = url.appendingPathComponent("inner.bin")
            try! "payload".write(to: inner, atomically: true, encoding: .utf8)
            let old = Date().addingTimeInterval(-4 * 24 * 3600)
            // A age-eligible directory has dead contents.  `nestedStale:
            // false` models the live case the top-level mtime misses: a
            // directory whose own mtime has gone cold while a file inside it
            // is still being written.
            if nestedStale ?? stale {
                try! fm.setAttributes([.modificationDate: old], ofItemAtPath: inner.path)
            }
            if stale {
                try! fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            }
            return url
        }

        // Age-eligible: stale regular file and stale directory.
        write("dead-stale.txt", stale: true)
        _ = mkdir("dead-dir", stale: true)
        // Live: a cold directory mtime over still-written contents.
        _ = mkdir("active-dir", stale: true, nestedStale: false)
        // Live: fresh file touched just now.
        write("fresh.txt", stale: false)

        // Registered git worktree (injected provider) and a checkout the
        // provider cannot enumerate (top-level .git file).
        let wt = mkdir("lane-worktree", stale: true)
        try! "gitdir: /elsewhere".write(to: wt.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        var worktreeSet = worktrees
        worktreeSet.insert(wt.path)

        // Active conversion-batch staging: pipeline name prefix, and a
        // marker file inside an otherwise ordinary directory.
        _ = mkdir("vc-014", stale: true)
        let marked = mkdir("export-job", stale: true)
        try! "{}".write(to: marked.appendingPathComponent("export_state.json"), atomically: true, encoding: .utf8)

        // Fleet locks: adjacent sentinel, and fleet.lock inside a directory.
        write("locked.bin", stale: true)
        try! "".write(to: root.appendingPathComponent("locked.bin.lock"), atomically: true, encoding: .utf8)
        let fleetDir = mkdir("fleet-job", stale: true)
        try! "".write(to: fleetDir.appendingPathComponent("fleet.lock"), atomically: true, encoding: .utf8)

        // Symlink: never followed, even when its target is stale.
        try! fm.createSymbolicLink(at: root.appendingPathComponent("link-to-dead"),
                                  withDestinationURL: root.appendingPathComponent("dead-stale.txt"))

        let cleaner = DiskCleaner(tempRootDirectory: root, worktreePathsProvider: { worktreeSet }, tempMetadataProvider: Self.tempFixtureMetadata)
        return (cleaner, root)
    }

    func testScanTempFilesListsOnlyDeadEntries() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertTrue(titles.contains("dead-stale.txt"), "stale temp file must be listed")
        XCTAssertTrue(titles.contains("dead-dir"), "stale temp directory must be listed")
        XCTAssertFalse(titles.contains("fresh.txt"), "fresh file must not be listed as dead")
    }

    func testScanTempFilesSkipsDirectoryWithLiveNestedContent() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertFalse(
            titles.contains("active-dir"),
            "a directory whose mtime is old but whose contents are still being written is not stale"
        )
    }

    func testScanTempFilesSkipsWorktrees() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertFalse(titles.contains("lane-worktree"), "registered worktree must never be listed")
    }

    func testScanTempFilesSkipsBatchStaging() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertFalse(titles.contains("vc-014"), "pipeline batch prefix must be skipped")
        XCTAssertFalse(titles.contains("export-job"), "directory with a batch marker file must be skipped")
    }

    func testScanTempFilesSkipsLockedFiles() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertFalse(titles.contains("locked.bin"), "lock-held file must never be listed")
        XCTAssertFalse(titles.contains("fleet-job"), "directory with fleet.lock must never be listed")
    }

    func testScanTempFilesSkipsSymlinks() {
        let (cleaner, _) = makeTempFixture()
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertFalse(titles.contains("link-to-dead"), "symlinks must never be followed or listed")
    }

    func testScanTempFilesItemsCarryDrillDownFields() {
        let (cleaner, root) = makeTempFixture()
        let items = cleaner.scanTempFiles()
        XCTAssertFalse(items.isEmpty)
        // `FileManager.temporaryDirectory` is `/var/folders/...`, a symlink
        // to `/private/var/folders/...`.  Compare the resolved forms so the
        // assertion matches the scan and the safety guard.
        let rootPath = root.resolvingSymlinksInPath().path
        for item in items {
            XCTAssertEqual(item.category, .tempFiles)
            XCTAssertFalse(item.title.isEmpty, "filename must be present")
            let itemPath = URL(fileURLWithPath: item.path).resolvingSymlinksInPath().path
            XCTAssertTrue(itemPath.hasPrefix(rootPath), "full path must be present")
            XCTAssertNotNil(item.lastModified, "modified date must be present")
            XCTAssertGreaterThan(item.bytes, 0, "size must be present")
            XCTAssertFalse(item.isSelected, "temp items must require explicit per-item selection")
        }
    }

    func testIsSafeToDeleteAcceptsOnlyTempRoot() {
        let (cleaner, root) = makeTempFixture()
        XCTAssertTrue(
            cleaner.isSafeToDelete(url: root.appendingPathComponent("dead-stale.txt"), category: .tempFiles),
            "items under the temp root must be deletable"
        )
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: root, category: .tempFiles),
            "the temp root itself must never be deletable"
        )
        XCTAssertFalse(
            cleaner.isSafeToDelete(url: URL(fileURLWithPath: "/tmp/elsewhere.txt"), category: .tempFiles),
            "paths outside the injected temp root must be rejected"
        )
    }

    func testScanTempFilesEmptyRootScansClean() {
        let fm = FileManager.default
        let root = tempDirectory.appendingPathComponent("emptytmp_\(UUID().uuidString)", isDirectory: true)
        try! fm.createDirectory(at: root, withIntermediateDirectories: true)
        let cleaner = DiskCleaner(tempRootDirectory: root, worktreePathsProvider: { [] })
        XCTAssertTrue(cleaner.scanTempFiles().isEmpty)
    }

    func testScanTempFilesSkipsDirectoryWithNestedGitCheckout() {
        let fm = FileManager.default
        let root = tempDirectory.appendingPathComponent("nestedgit_\(UUID().uuidString)", isDirectory: true)
        try! fm.createDirectory(at: root, withIntermediateDirectories: true)
        let old = Date().addingTimeInterval(-4 * 24 * 3600)

        func staleDir(_ name: String, under: URL? = nil) -> URL {
            let parent = under ?? root
            let url = parent.appendingPathComponent(name, isDirectory: true)
            try! fm.createDirectory(at: url, withIntermediateDirectories: true)
            let inner = url.appendingPathComponent("inner.bin")
            try! "payload".write(to: inner, atomically: true, encoding: .utf8)
            try! fm.setAttributes([.modificationDate: old], ofItemAtPath: inner.path)
            try! fm.setAttributes([.modificationDate: old], ofItemAtPath: url.path)
            return url
        }

        _ = staleDir("dead-dir")

        // Stale container holding a nested checkout one level down.
        let container = staleDir("container")
        let nested = staleDir("checkout", under: container)
        try! "gitdir: /elsewhere".write(to: nested.appendingPathComponent(".git"), atomically: true, encoding: .utf8)
        try! fm.setAttributes([.modificationDate: old], ofItemAtPath: container.path)

        // Stale container whose child is a registered worktree (no .git file).
        let wrap = staleDir("wrap")
        let lane = staleDir("lane", under: wrap)
        try! fm.setAttributes([.modificationDate: old], ofItemAtPath: wrap.path)

        let worktrees: Set<String> = [(lane.path as NSString).standardizingPath]
        let cleaner = DiskCleaner(tempRootDirectory: root, worktreePathsProvider: { worktrees }, tempMetadataProvider: Self.tempFixtureMetadata)
        let titles = Set(cleaner.scanTempFiles().map(\.title))
        XCTAssertTrue(titles.contains("dead-dir"), "a dead directory with no nested git must still be listed")
        XCTAssertFalse(titles.contains("container"), "directory holding a nested git checkout must not be listed")
        XCTAssertFalse(titles.contains("wrap"), "directory holding a nested registered worktree must not be listed")
        XCTAssertFalse(titles.contains("checkout"))
        XCTAssertFalse(titles.contains("lane"))
    }

    func testWorktreePathCacheIsStableAcrossCalls() {
        XCTAssertEqual(DiskCleaner.worktreeCacheTTL, 300)
        let first = DiskCleaner.defaultWorktreePaths()
        let second = DiskCleaner.defaultWorktreePaths()
        XCTAssertEqual(first, second, "a second call must reuse the cached worktree set")
    }

    func testResolvedPathAgreesOnSymlinkedTempRoots() {
        let viaTmp = DiskCleaner.resolvedPath("/tmp")
        let viaPrivate = DiskCleaner.resolvedPath("/private/tmp")
        XCTAssertEqual(viaTmp, viaPrivate)
        XCTAssertFalse(viaTmp.isEmpty)
    }

    // MARK: - Volume Awareness & Symlink Tests

    func testDetectVolumeInternalMacintoshHD() {
        let internalURL = URL(fileURLWithPath: "/Users")
        let (isExternal, volumeName) = DiskCleaner.detectVolume(for: internalURL)
        XCTAssertFalse(isExternal)
        XCTAssertEqual(volumeName, "Macintosh HD")
    }

    func testDetectVolumeExternalDrivePrefix() {
        let externalURL = URL(fileURLWithPath: "/Volumes/External/Cache/test")
        let (isExternal, volumeName) = DiskCleaner.detectVolume(for: externalURL)
        XCTAssertTrue(isExternal)
        XCTAssertEqual(volumeName, "External")
    }

    func testCleanItemAutoDetectsVolumeAndSymlinks() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetDir = tempDir.appendingPathComponent("target_folder")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let symlinkURL = tempDir.appendingPathComponent("symlink_folder")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetDir)

        let normalItem = CleanItem(
            category: .userCaches,
            title: "Normal",
            subtitle: targetDir.path,
            url: targetDir,
            bytes: 1024,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )
        XCTAssertFalse(normalItem.isSymlink)
        XCTAssertFalse(normalItem.isExternal)

        let symlinkItem = CleanItem(
            category: .userCaches,
            title: "Symlink",
            subtitle: symlinkURL.path,
            url: symlinkURL,
            bytes: 2048,
            fileCount: 2,
            lastModified: Date(),
            isSelected: true
        )
        XCTAssertTrue(symlinkItem.isSymlink)
    }

    func testCleaningSymlinkPreservesSymlinkAndCleansContents() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // The target stays inside the item's category scope
        // (~/Library/Caches): a link whose target escapes that scope is now
        // refused outright (see testCleanRefusesSymlinkTargetEscapingCategoryScope).
        let targetDir = tempDir.appendingPathComponent("Library/Caches/real_cache_target", isDirectory: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let dummyFile = targetDir.appendingPathComponent("cache_entry.bin")
        try Data("cache data".utf8).write(to: dummyFile)

        let cachesDir = tempDir.appendingPathComponent("Library/Caches", isDirectory: true)
        try FileManager.default.createDirectory(at: cachesDir, withIntermediateDirectories: true)
        let symlinkURL = cachesDir.appendingPathComponent("cache_symlink")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: targetDir)

        let cleaner = DiskCleaner(
            makeSnapshot: { (true, "test-snap") },
            homeDirectory: tempDir
        )

        let item = CleanItem(
            category: .userCaches,
            title: "Symlink Cache",
            subtitle: symlinkURL.path,
            url: symlinkURL,
            bytes: 10,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )

        XCTAssertTrue(item.isSymlink)
        let result = await cleaner.clean(items: [item], createSnapshot: false)
        XCTAssertEqual(result.itemsRemoved, 1)

        // The symlink itself MUST still exist!
        let symlinkStillExists = FileManager.default.fileExists(atPath: symlinkURL.path)
        XCTAssertTrue(symlinkStillExists, "Cleaning must preserve the symlink so external offload setup is not broken")

        // The target directory exists, but child file was removed
        let targetContents = try FileManager.default.contentsOfDirectory(at: targetDir, includingPropertiesForKeys: nil)
        XCTAssertTrue(targetContents.isEmpty, "The child files inside target should have been cleaned")
    }

    // MARK: - Hands-off markers (.janitor-keep)

    /// A cache tree under the injected home: `Library/Caches/<name>/inner/data.bin`,
    /// plus a marker at `inner/<markerName>` when one is asked for.
    private func makeCacheTree(_ name: String, markerName: String? = nil) throws -> URL {
        let fm = FileManager.default
        let tree = tempDirectory.appendingPathComponent("Library/Caches/\(name)", isDirectory: true)
        let inner = tree.appendingPathComponent("inner", isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: inner.appendingPathComponent("data.bin"))
        if let markerName {
            try Data().write(to: inner.appendingPathComponent(markerName))
        }
        return tree
    }

    func testAFailedSafetySnapshotStopsTheCleanAndSaysSoInTheWordsTheRunnerReads() async throws {
        // The unattended runner takes one snapshot per run and stops the run
        // when that snapshot fails.  It recognizes the failure by this prefix.
        let tree = try makeCacheTree("com.example.snapfail")
        let cleaner = DiskCleaner(makeSnapshot: { (false, nil) }, homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "com.example.snapfail",
            subtitle: tree.path,
            url: tree,
            bytes: 5,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )

        let result = await cleaner.clean(items: [item], createSnapshot: true, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tree.path), "nothing is deleted without a rollback point")
        XCTAssertTrue(result.errors.contains { $0.hasPrefix(DiskCleaner.snapshotFailedPrefix) })
        XCTAssertNil(result.snapshotName)
    }

    func testIsSafeToDeleteRefusesATreeWithAMarkerInsideIt() throws {
        // The marker is not on the tree or on a parent of it, so `isKept`
        // alone cannot see it.  Deleting the tree would take the marker with
        // it, so the guard has to ask the inside question too.
        let marked = try makeCacheTree("com.example.marked", markerName: KeepSentinel.fileName)
        let plain = try makeCacheTree("com.example.plain")
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)

        XCTAssertFalse(cleaner.isSafeToDelete(url: marked, category: .userCaches),
                       "a tree with a marker inside it is hands off")
        XCTAssertTrue(cleaner.isSafeToDelete(url: plain, category: .userCaches),
                      "a sibling with no marker is still cleanable")
    }

    func testIsSafeToDeleteSeesAMarkerSpelledInAnyCase() throws {
        // The Python probe is `find -iname`, so `.JANITOR-KEEP` counts there.
        // The Swift guard has to agree, or the two cleaners disagree about the
        // same tree.
        let marked = try makeCacheTree("com.example.upper", markerName: ".JANITOR-KEEP")
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        XCTAssertFalse(cleaner.isSafeToDelete(url: marked, category: .userCaches))
    }

    func testCleanLeavesATreeWithAMarkerInsideIt() async throws {
        let marked = try makeCacheTree("com.example.keepme", markerName: KeepSentinel.fileName)
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "com.example.keepme",
            subtitle: marked.path,
            url: marked,
            bytes: 5,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 0, "nothing under a marked tree is removed")
        XCTAssertEqual(result.errors, [], "a hands-off tree is skipped quietly, as a parent marker is")
        XCTAssertTrue(FileManager.default.fileExists(atPath: marked.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: marked.appendingPathComponent("inner/\(KeepSentinel.fileName)").path
        ), "the operator's marker survives")
    }

    func testCleanLeavesTheTargetOfASymlinkWithAMarkerInsideIt() async throws {
        // A symlink item has its target's children trashed, so the marker
        // that matters is in the target, not at the link.
        let fm = FileManager.default
        let target = tempDirectory.appendingPathComponent("offload_target", isDirectory: true)
        let inner = target.appendingPathComponent("inner", isDirectory: true)
        try fm.createDirectory(at: inner, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: inner.appendingPathComponent("data.bin"))
        try Data().write(to: inner.appendingPathComponent(KeepSentinel.fileName))

        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        let link = caches.appendingPathComponent("cache_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "Linked Cache",
            subtitle: link.path,
            url: link,
            bytes: 5,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )
        XCTAssertTrue(item.isSymlink)

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 0)
        XCTAssertTrue(fm.fileExists(atPath: inner.appendingPathComponent("data.bin").path),
                      "the target's contents are untouched")
        XCTAssertTrue(fm.fileExists(atPath: inner.appendingPathComponent(KeepSentinel.fileName).path))
    }

    func testCleanRefusesSymlinkTargetEscapingCategoryScope() async throws {
        // A link inside Library/Caches whose target is a Documents file must
        // not smuggle the Documents file into a userCaches clean: resolving
        // the target before the category-prefix check refuses the item.
        let fm = FileManager.default
        let docs = tempDirectory.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let secret = docs.appendingPathComponent("secret.txt")
        try Data("important".utf8).write(to: secret)
        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        try fm.createDirectory(at: caches, withIntermediateDirectories: true)
        let link = caches.appendingPathComponent("evil_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: secret)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "evil_link",
            subtitle: link.path,
            url: link,
            bytes: 9,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )
        XCTAssertTrue(item.isSymlink)

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 0, "a link whose target escapes the category scope deletes nothing")
        XCTAssertTrue(result.errors.contains { $0.contains("symlink target") }, "the escape is recorded, not silent")
        XCTAssertTrue(fm.fileExists(atPath: secret.path), "the Documents target survives")
        XCTAssertTrue(fm.fileExists(atPath: link.path), "the link itself survives")
    }

    func testCleanHonorsPerChildExclusionsInsideSymlinkTarget() async throws {
        // A link whose target stays in scope: each child is re-checked, so an
        // excluded child survives while its sibling is cleaned.
        let fm = FileManager.default
        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        let target = caches.appendingPathComponent("real_target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let keep = target.appendingPathComponent("keep.bin")
        let drop = target.appendingPathComponent("drop.bin")
        try Data("keep".utf8).write(to: keep)
        try Data("drop".utf8).write(to: drop)
        let link = caches.appendingPathComponent("cache_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        var exclusions = CleanerExclusions()
        exclusions.excludedPaths = [keep.path]
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "cache_link",
            subtitle: link.path,
            url: link,
            bytes: 8,
            fileCount: 2,
            lastModified: Date(),
            isSelected: true
        )

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: exclusions)

        XCTAssertEqual(result.itemsRemoved, 1)
        XCTAssertTrue(fm.fileExists(atPath: keep.path), "the excluded child survives")
        XCTAssertFalse(fm.fileExists(atPath: drop.path), "the non-excluded child is cleaned")
        XCTAssertTrue(fm.fileExists(atPath: link.path), "the link itself is preserved")
    }

    func testCleanDeletesATrashLinkPointingOutsideTheTrash() async throws {
        // A symlink already in ~/.Trash is deleted by unlinking the link
        // itself, which never touches the target.  The target-scope gate
        // must not refuse it: every trash link points outside the trash by
        // definition, or emptying the trash could never finish.
        let fm = FileManager.default
        let docs = tempDirectory.appendingPathComponent("Documents", isDirectory: true)
        try fm.createDirectory(at: docs, withIntermediateDirectories: true)
        let outside = docs.appendingPathComponent("moved-away.txt")
        try Data("moved".utf8).write(to: outside)
        let trash = tempDirectory.appendingPathComponent(".Trash", isDirectory: true)
        try fm.createDirectory(at: trash, withIntermediateDirectories: true)
        let link = trash.appendingPathComponent("old_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .trash,
            title: "old_link",
            subtitle: link.path,
            url: link,
            bytes: 6,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 1, "a trash link is unlinked even though its target is outside the trash")
        XCTAssertFalse(fm.fileExists(atPath: link.path), "the link itself is gone")
        XCTAssertTrue(fm.fileExists(atPath: outside.path), "the outside target is untouched")
    }

    func testCleanTakesTheSymlinkBranchOnALiveLinkWithAStaleFlag() async throws {
        // The scan-time isSymlink flag can go stale; the gate re-checks the
        // live filesystem.  The clean branch must use the same live test,
        // or a real link falls through to the plain branch and the link
        // itself is trashed instead of preserved.
        let fm = FileManager.default
        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        let target = caches.appendingPathComponent("live_target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("cache".utf8).write(to: target.appendingPathComponent("entry.bin"))
        let link = caches.appendingPathComponent("stale_flag_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "stale_flag_link",
            subtitle: link.path,
            url: link,
            bytes: 5,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true,
            isSymlink: false
        )

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 1)
        XCTAssertTrue(fm.fileExists(atPath: link.path), "the live link is preserved despite the stale flag")
        XCTAssertTrue((try? fm.contentsOfDirectory(at: target, includingPropertiesForKeys: nil))?.isEmpty ?? false,
                      "the target contents are cleaned")
    }

    func testCleanCountsNoSuccessWhenEverySymlinkChildIsSkipped() async throws {
        // All children excluded: nothing is removed, so the item must not
        // count as removed.  Claiming success would overstate the reclaim
        // in the panel summary.
        let fm = FileManager.default
        let caches = tempDirectory.appendingPathComponent("Library/Caches", isDirectory: true)
        let target = caches.appendingPathComponent("all_skipped_target", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        let only = target.appendingPathComponent("only.bin")
        try Data("keep".utf8).write(to: only)
        let link = caches.appendingPathComponent("skipped_link")
        try fm.createSymbolicLink(at: link, withDestinationURL: target)

        var exclusions = CleanerExclusions()
        exclusions.excludedPaths = [only.path]
        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let item = CleanItem(
            category: .userCaches,
            title: "skipped_link",
            subtitle: link.path,
            url: link,
            bytes: 4,
            fileCount: 1,
            lastModified: Date(),
            isSelected: true
        )

        let result = await cleaner.clean(items: [item], createSnapshot: false, exclusions: exclusions)

        XCTAssertEqual(result.itemsRemoved, 0, "an item with nothing removed is not counted as removed")
        XCTAssertTrue(fm.fileExists(atPath: only.path))
        XCTAssertTrue(fm.fileExists(atPath: link.path))
        XCTAssertFalse(result.errors.isEmpty, "the skipped item is reported, not silent")
    }

    func testScanCrashReporterOffersChildrenNotTheFolderItself() {
        // The category's safety rule allows CrashReporter's CONTENTS and
        // refuses the folder:  an item for the folder could never be
        // cleaned and surfaced only as a safety error in every run's
        // record.  The scan must offer the contents instead.
        let fm = FileManager.default
        let crashDir = tempDirectory
            .appendingPathComponent("Library/Application Support/CrashReporter", isDirectory: true)
        let retired = crashDir.appendingPathComponent("Retired", isDirectory: true)
        try? fm.createDirectory(at: retired, withIntermediateDirectories: true)
        try? "x".write(to: crashDir.appendingPathComponent("MyApp-2026-11-27.crash"), atomically: true, encoding: .utf8)
        try? "y".write(to: retired.appendingPathComponent("old.diag"), atomically: true, encoding: .utf8)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let crashItems = cleaner.scanLogsAndDiagnostics().filter { $0.subtitle.contains("CrashReporter") }
        XCTAssertFalse(crashItems.isEmpty, "CrashReporter contents must be offered")
        for item in crashItems {
            XCTAssertNotEqual(item.url.standardizedFileURL.path, crashDir.standardizedFileURL.path,
                              "the CrashReporter folder itself must never be an item")
            XCTAssertTrue(cleaner.isSafeToDelete(url: item.url, category: item.category),
                          "every offered item must pass the category's own safety rule: \(item.url.path)")
        }
    }

    /// Scans the fixture CrashReporter directory and returns only its items.
    private func crashReporterItems(under crashDir: URL, cleaner: DiskCleaner) -> [CleanItem] {
        let prefix = crashDir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        return cleaner.scanLogsAndDiagnostics().filter {
            $0.url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path + "/" == prefix
        }
    }

    func testCleanCrashReporterChildrenPreservesTheFolderItself() async throws {
        let fm = FileManager.default
        let crashDir = tempDirectory
            .appendingPathComponent("Library/Application Support/CrashReporter", isDirectory: true)
        let retired = crashDir.appendingPathComponent("Retired", isDirectory: true)
        try fm.createDirectory(at: retired, withIntermediateDirectories: true)
        let crashFile = crashDir.appendingPathComponent("MyApp-2026-11-27.crash")
        let oldDiag = retired.appendingPathComponent("old.diag")
        try "x".write(to: crashFile, atomically: true, encoding: .utf8)
        try "y".write(to: oldDiag, atomically: true, encoding: .utf8)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let crashItems = crashReporterItems(under: crashDir, cleaner: cleaner)
        XCTAssertEqual(crashItems.count, 2, "one file and one subfolder are offered")

        let result = await cleaner.clean(items: crashItems, createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 2)
        XCTAssertTrue(fm.fileExists(atPath: crashDir.path), "the CrashReporter folder itself must survive")
        XCTAssertFalse(fm.fileExists(atPath: crashFile.path))
        XCTAssertFalse(fm.fileExists(atPath: retired.path))
    }

    func testCleanCrashReporterChildHonorsExclusions() async throws {
        let fm = FileManager.default
        let crashDir = tempDirectory
            .appendingPathComponent("Library/Application Support/CrashReporter", isDirectory: true)
        try fm.createDirectory(at: crashDir, withIntermediateDirectories: true)
        let keep = crashDir.appendingPathComponent("keep.crash")
        let drop = crashDir.appendingPathComponent("drop.crash")
        try "x".write(to: keep, atomically: true, encoding: .utf8)
        try "y".write(to: drop, atomically: true, encoding: .utf8)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let crashItems = crashReporterItems(under: crashDir, cleaner: cleaner)
        XCTAssertEqual(crashItems.count, 2)
        var exclusions = CleanerExclusions()
        exclusions.addPath(keep.path)

        let result = await cleaner.clean(items: crashItems, createSnapshot: false, exclusions: exclusions)

        XCTAssertEqual(result.itemsRemoved, 1, "the excluded child is skipped")
        XCTAssertTrue(fm.fileExists(atPath: keep.path), "an excluded crash report survives")
        XCTAssertFalse(fm.fileExists(atPath: drop.path))
    }

    func testCleanCrashReporterChildSymlinkWithEscapingTargetIsRefused() async throws {
        // A link inside CrashReporter whose target lives outside the
        // category's scope must not smuggle that target into the clean:
        // the refusal that used to fire on the folder itself now guards
        // every child the scan offers.
        let fm = FileManager.default
        let outside = tempDirectory.appendingPathComponent("Elsewhere", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: true)
        let secret = outside.appendingPathComponent("secret.txt")
        try Data("important".utf8).write(to: secret)
        let crashDir = tempDirectory
            .appendingPathComponent("Library/Application Support/CrashReporter", isDirectory: true)
        try fm.createDirectory(at: crashDir, withIntermediateDirectories: true)
        let link = crashDir.appendingPathComponent("offload")
        try fm.createSymbolicLink(at: link, withDestinationURL: outside)

        let cleaner = DiskCleaner(homeDirectory: tempDirectory)
        let crashItems = crashReporterItems(under: crashDir, cleaner: cleaner)
        XCTAssertTrue(crashItems.isEmpty, "discovery refuses links before reading their target")
        // Independently exercise delete-time validation of a stale/manual item,
        // even when discovery already refused the escaping target.
        let staleItem = CleanItem(category: .logsAndDiagnostics, title: "Escaping link",
            subtitle: link.path, url: link, bytes: 9, fileCount: 1,
            lastModified: nil, isSelected: true, isSymlink: true)
        let result = await cleaner.clean(items: [staleItem], createSnapshot: false, exclusions: CleanerExclusions())

        XCTAssertEqual(result.itemsRemoved, 0, "a link whose target escapes the category scope deletes nothing")
        XCTAssertTrue(result.errors.contains { $0.contains("symlink target") }, "the escape is recorded, not silent")
        XCTAssertTrue(fm.fileExists(atPath: secret.path), "the outside target survives")
        XCTAssertTrue(fm.fileExists(atPath: link.path), "the link itself survives")
    }
    func testCrashReporterChildrenShareTraversalDeadline() throws {
        let fm = FileManager.default
        let crashDir = tempDirectory.appendingPathComponent("Library/Application Support/CrashReporter", isDirectory: true)
        for index in 0..<40 {
            let child = crashDir.appendingPathComponent("group-\(index)", isDirectory: true)
            try fm.createDirectory(at: child, withIntermediateDirectories: true)
            for file in 0..<20 {
                try "x".write(to: child.appendingPathComponent("report-\(file).crash"), atomically: true, encoding: .utf8)
            }
        }
        var clock: TimeInterval = 0
        let cleaner = DiskCleaner(scanUptime: {
            clock += 0.001
            return clock
        }, homeDirectory: tempDirectory)
        let items = crashReporterItems(under: crashDir, cleaner: cleaner)
        XCTAssertFalse(items.isEmpty)
        XCTAssertLessThan(items.count, 40, "child walks must not each reset the root traversal deadline")
        XCTAssertLessThan(clock, 1, "one target cap, not forty target caps or the global eight-second cap")
    }

}
