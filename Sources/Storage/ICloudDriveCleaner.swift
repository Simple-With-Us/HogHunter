import Foundation

/// The iCloud Cleaner (HH-250, owner December 2):  a separate choice beside
/// the Standard / Extreme cleaner that looks through the owner's own iCloud
/// Drive (and Desktop and Documents when they sync there) for downloaded
/// copies it can remove from this Mac, and for junk and large files that use
/// iCloud storage.
///
/// What it may change:  only Remove Download, which evicts the local copy of
/// a downloaded, fully uploaded, regular file.  The file stays in iCloud and
/// downloads again when opened.  Junk and large files are listed for the
/// owner to review and reveal in Finder; this tool deletes nothing from
/// iCloud.  Deleting an iCloud file sends it through the Mac Trash and iCloud's
/// own retention, and until that path is verified end to end (including what
/// Hog Hunter's Trash emptying does to it) there is no delete.
///
/// Scope:  `~/Library/Mobile Documents/com~apple~CloudDocs` and, when they are
/// iCloud items, `~/Desktop` and `~/Documents`.  Other apps' iCloud
/// containers hold their own data and are never read.  Mac-only:  no phone
/// route, no snapshot field, no regimen path.
final class ICloudDriveCleaner: @unchecked Sendable {

    /// What the scan needs to know about one entry.  `nil` from the provider
    /// means the entry could not be read; it is skipped, never guessed.
    struct Facts: Equatable, Sendable {
        var isRegularFile: Bool
        var isPackage: Bool
        var isUbiquitous: Bool
        var isDownloaded: Bool
        var isUploaded: Bool
        /// Bytes this entry takes on this Mac.
        var allocatedBytes: UInt64
        /// The file's size, which is what it uses in iCloud.
        var logicalBytes: UInt64
        var modified: Date?
    }

    enum Kind: String, CaseIterable, Sendable {
        /// Downloaded and uploaded:  the copy on this Mac can go.
        case downloadedCopy
        /// Disk images and installer packages kept in iCloud.
        case installer
        /// Very large files untouched for a long time.
        case largeOld
        /// "Name 2.ext" or "Name copy.ext" beside "Name.ext" of the same size.
        case possibleCopy

        var title: String {
            switch self {
            case .downloadedCopy: return "Downloaded Copies"
            case .installer: return "Installers in iCloud"
            case .largeOld: return "Large Files Untouched for a Year"
            case .possibleCopy: return "Possible Duplicate Copies"
            }
        }

        var explanation: String {
            switch self {
            case .downloadedCopy:
                return "Files downloaded to this Mac and safely in iCloud.\u{00A0} Removing the download frees space here; the file stays in iCloud and downloads again when you open it."
            case .installer:
                return "Disk images and installer packages using iCloud storage.\u{00A0} Review them and delete the ones you no longer need in Finder."
            case .largeOld:
                return "Files of 500 MB or more that have not changed in a year.\u{00A0} Review them in Finder."
            case .possibleCopy:
                return "Files named like a copy of a file of the same size beside them.\u{00A0} The contents were not compared, so check before deleting."
            }
        }
    }

    struct Finding: Identifiable, Hashable, Sendable {
        var kind: Kind
        var url: URL
        var title: String
        var subtitle: String
        var bytesOnMac: UInt64
        var bytesInICloud: UInt64
        var modified: Date?
        /// Remove Download is possible:  downloaded, uploaded, a regular file.
        var canRemoveDownload: Bool
        var id: String { url.path }
    }

    struct Report: Equatable, Sendable {
        var findings: [Finding]
        var isPartial: Bool
        var scannedAt: Date
        /// No iCloud Drive folder was found on this Mac.
        var iCloudDriveMissing: Bool

        func findings(_ kind: Kind) -> [Finding] { findings.filter { $0.kind == kind } }
        var downloadedBytes: UInt64 { findings.filter(\.canRemoveDownload).reduce(0) { $0 &+ $1.bytesOnMac } }
    }

    struct RemoveResult: Equatable, Sendable {
        var removed: Int
        var bytesFreed: UInt64
        var skipped: Int
        var errors: [String]
    }

    static let installerExtensions: Set<String> = ["dmg", "pkg", "mpkg", "iso", "xip", "msi", "exe"]
    static let downloadedCopyMinimum: UInt64 = 50 * 1024 * 1024
    static let installerMinimum: UInt64 = 20 * 1024 * 1024
    static let largeOldMinimum: UInt64 = 500 * 1024 * 1024
    static let largeOldAge: TimeInterval = 365 * 24 * 3600
    static let possibleCopyMinimum: UInt64 = 20 * 1024 * 1024
    static let entryCap = 300_000
    static let timeLimit: TimeInterval = 30

    private let home: URL
    private let facts: (URL) -> Facts?
    private let evict: (URL) throws -> Void
    private let isKept: (URL) -> Bool
    private let isExcluded: (String) -> Bool
    private let now: () -> Date
    private let uptime: () -> TimeInterval
    private let entryCap: Int
    private let timeLimit: TimeInterval

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser,
         facts: @escaping (URL) -> Facts? = ICloudDriveCleaner.readFacts,
         evict: @escaping (URL) throws -> Void = { try FileManager.default.evictUbiquitousItem(at: $0) },
         isKept: @escaping (URL) -> Bool = { KeepSentinel.isKept(url: $0, fileManager: .default) },
         isExcluded: @escaping (String) -> Bool = { CleanerExclusions.load().isPathExcluded($0) },
         now: @escaping () -> Date = { Date() },
         uptime: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         entryCap: Int = ICloudDriveCleaner.entryCap,
         timeLimit: TimeInterval = ICloudDriveCleaner.timeLimit) {
        self.home = home.standardizedFileURL
        self.facts = facts
        self.evict = evict
        self.isKept = isKept
        self.isExcluded = isExcluded
        self.now = now
        self.uptime = uptime
        self.entryCap = entryCap
        self.timeLimit = timeLimit
    }

    static func readFacts(_ url: URL) -> Facts? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isPackageKey, .isUbiquitousItemKey,
                                         .ubiquitousItemDownloadingStatusKey, .ubiquitousItemIsUploadedKey,
                                         .fileAllocatedSizeKey, .totalFileAllocatedSizeKey, .fileSizeKey,
                                         .contentModificationDateKey]
        guard let values = try? url.resourceValues(forKeys: keys) else { return nil }
        let ubiquitous = values.isUbiquitousItem ?? false
        return Facts(
            isRegularFile: values.isRegularFile ?? false,
            isPackage: values.isPackage ?? false,
            isUbiquitous: ubiquitous,
            isDownloaded: ubiquitous && values.ubiquitousItemDownloadingStatus == .current,
            isUploaded: ubiquitous && values.ubiquitousItemIsUploaded == true,
            allocatedBytes: UInt64(max(0, values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)),
            logicalBytes: UInt64(max(0, values.fileSize ?? 0)),
            modified: values.contentModificationDate)
    }

    // MARK: - Scope

    var iCloudDriveRoot: URL {
        home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
    }

    /// The folders a scan walks.  Desktop and Documents count only when they
    /// are iCloud items themselves; the links to them inside iCloud Drive are
    /// not followed, so nothing is walked twice.
    func roots() -> [URL] {
        var result: [URL] = []
        if FileManager.default.fileExists(atPath: iCloudDriveRoot.path) { result.append(iCloudDriveRoot) }
        for name in ["Desktop", "Documents"] {
            let url = home.appendingPathComponent(name, isDirectory: true)
            if facts(url)?.isUbiquitous == true { result.append(url) }
        }
        return result
    }

    /// Whether `url` is inside one of the scanned roots.  The clean checks
    /// this again, so a finding cannot point outside the scope.
    func isInScope(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return roots().contains { root in
            let base = root.standardizedFileURL.path
            return path.hasPrefix(base + "/")
        }
    }

    // MARK: - Scan

    func scan(isCancelled: () -> Bool = { false }) -> Report {
        let started = uptime()
        let ageLine = now().addingTimeInterval(-Self.largeOldAge)
        var findings: [Finding] = []
        var partial = false
        var count = 0
        let found = roots()
        let fm = FileManager.default

        for root in found {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil,
                                                 options: [.skipsHiddenFiles, .skipsPackageDescendants]) else {
                partial = true
                continue
            }
            for case let url as URL in enumerator {
                count += 1
                if isCancelled() || count > entryCap || uptime() - started > timeLimit {
                    partial = true
                    break
                }
                guard let fact = facts(url) else { continue }
                // Packages hold many files iCloud tracks separately; a
                // package-level action is out of scope.
                if fact.isPackage { enumerator.skipDescendants(); continue }
                guard fact.isRegularFile, fact.isUbiquitous, fact.isUploaded else { continue }
                // The keep marker and exclusion checks read every parent, so
                // they run on the few candidates, not on every entry; a
                // marker in any parent folder still protects the file.
                guard let finding = classify(url, fact, ageLine: ageLine),
                      !isExcluded(url.path), !isKept(url) else { continue }
                findings.append(finding)
            }
            if partial { break }
        }

        let order = Dictionary(uniqueKeysWithValues: Kind.allCases.enumerated().map { ($1, $0) })
        findings.sort {
            order[$0.kind]! != order[$1.kind]! ? order[$0.kind]! < order[$1.kind]! : $0.bytesInICloud > $1.bytesInICloud
        }
        return Report(findings: findings, isPartial: partial, scannedAt: now(),
                      iCloudDriveMissing: !FileManager.default.fileExists(atPath: iCloudDriveRoot.path))
    }

    /// One file lands in one group, the most specific that applies.
    func classify(_ url: URL, _ fact: Facts, ageLine: Date) -> Finding? {
        let canRemove = fact.isDownloaded && fact.isUploaded && fact.isRegularFile && fact.allocatedBytes > 0
        func finding(_ kind: Kind) -> Finding {
            Finding(kind: kind, url: url, title: url.lastPathComponent,
                    subtitle: url.path.replacingOccurrences(of: home.path, with: "~"),
                    bytesOnMac: fact.isDownloaded ? fact.allocatedBytes : 0,
                    bytesInICloud: fact.logicalBytes, modified: fact.modified, canRemoveDownload: canRemove)
        }
        if Self.installerExtensions.contains(url.pathExtension.lowercased()), fact.logicalBytes >= Self.installerMinimum {
            return finding(.installer)
        }
        if fact.logicalBytes >= Self.largeOldMinimum, let modified = fact.modified, modified < ageLine {
            return finding(.largeOld)
        }
        if fact.logicalBytes >= Self.possibleCopyMinimum, let original = Self.originalName(for: url) {
            let sibling = url.deletingLastPathComponent().appendingPathComponent(original)
            if let other = facts(sibling), other.isRegularFile, other.logicalBytes == fact.logicalBytes {
                return finding(.possibleCopy)
            }
        }
        if canRemove, fact.allocatedBytes >= Self.downloadedCopyMinimum {
            return finding(.downloadedCopy)
        }
        return nil
    }

    /// "Report 2.pdf" -> "Report.pdf", "Report copy.pdf" -> "Report.pdf",
    /// "Report copy 3.pdf" -> "Report.pdf"; nil for a name that is not a copy.
    static func originalName(for url: URL) -> String? {
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        let patterns = [#"^(.+) copy( \d+)?$"#, #"^(.+) \d{1,3}$"#]
        for pattern in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern),
                  let match = regex.firstMatch(in: stem, range: NSRange(stem.startIndex..., in: stem)),
                  let range = Range(match.range(at: 1), in: stem) else { continue }
            let base = String(stem[range])
            return ext.isEmpty ? base : base + "." + ext
        }
        return nil
    }

    // MARK: - Remove Download

    /// Evicts each finding's local copy after reading its state again.  Never
    /// deletes, never trashes, never touches anything outside the scope.
    func removeDownloads(_ findings: [Finding], isCancelled: () -> Bool = { false }) -> RemoveResult {
        var result = RemoveResult(removed: 0, bytesFreed: 0, skipped: 0, errors: [])
        for finding in findings {
            if isCancelled() { result.errors.append("Stopped before every download was removed."); break }
            guard isInScope(finding.url), !isKept(finding.url), !isExcluded(finding.url.path) else {
                result.skipped += 1
                continue
            }
            guard let fact = facts(finding.url), !fact.isPackage, fact.isRegularFile, fact.isUbiquitous,
                  fact.isDownloaded, fact.isUploaded, fact.allocatedBytes > 0 else {
                result.skipped += 1
                continue
            }
            do {
                try evict(finding.url)
                result.removed += 1
                result.bytesFreed &+= fact.allocatedBytes
            } catch {
                result.errors.append("Could not remove the download of \(finding.title).")
            }
        }
        return result
    }
}
