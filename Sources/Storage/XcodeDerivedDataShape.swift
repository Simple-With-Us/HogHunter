import Foundation

/// What Xcode writes in a DerivedData folder, and the questions that tell one
/// from any other folder (HH-285).
///
/// The Disk Cleaner lists DerivedData in two places it had never read: the
/// folder Xcode's Locations setting names, and the roots seats stage on the
/// external volume.  Both are identified the way `scripts/hoghunter-clean`
/// identifies them (`_xcode_setting_child_refusal`, `_xcode_shape_refusal` and
/// `_derived_data_identity_refusal`): by what is in the folder, never by its
/// name or its age.  An earlier temp cleanup quarantined real work (HH-180),
/// and these folders sit off the home volume, where this cleaner had refused
/// everything.
enum XcodeDerivedDataShape {
    /// What Xcode writes at the top of a project folder, by exact name.
    static let entries: Set<String> = [
        "Build", "CompilationCache.noindex", "Index.noindex", "Logs",
        "ModuleCache.noindex", "SDKExplicitPrecompiledModules",
        "SDKStatCaches.noindex", "SourcePackages", "TestResults", "info.plist",
        ".DS_Store"
    ]
    /// The caches Xcode writes inside a project folder, by exact name.
    static let caches: Set<String> = ["CompilationCache.noindex", "ModuleCache.noindex", "Index.noindex"]
    /// The caches Xcode keeps beside the project folders in its DerivedData
    /// folder.  They hold no `Build` and no `info.plist`, so a project folder's
    /// proof does not fit them; they are known by their exact names.
    static let sharedCaches: Set<String> = [
        "CompilationCache.noindex", "ModuleCache.noindex",
        "SDKExplicitPrecompiledModules", "SDKStatCaches.noindex"
    ]
    /// What Xcode writes under `Build`.
    static let buildChildren: Set<String> = ["Products", "Intermediates.noindex"]
    /// What SwiftPM writes under `SourcePackages`.
    static let sourcePackageChildren: Set<String> = [
        "artifacts", "checkouts", "repositories", "workspace-state.json",
        "plugins", "prebuilts", ".DS_Store"
    ]
    static let infoPlistMaxBytes = 64 * 1024

    /// Why one child of the folder Xcode's setting names is not positively
    /// Xcode's, or nil.
    ///
    /// A project folder there holds what Xcode writes: Build, Logs, Index,
    /// SourcePackages and an info.plist naming the workspace.  A resolution
    /// that never reached a build leaves Logs and SourcePackages alone, so that
    /// is Xcode's too.  The proof is that every entry at the top is one Xcode
    /// writes, none a link or another user's, and that Build and SourcePackages
    /// hold nothing but Xcode's and SwiftPM's own parts.  A folder with anything
    /// else at the top is left alone, whatever it is called.  The shared caches
    /// are known by their exact names.
    static func settingChildRefusal(at child: URL, fileManager: FileManager = .default, uid: uid_t = getuid()) -> String? {
        if let refusal = folderRefusal(child, uid: uid) { return refusal }
        let top: [String]
        do { top = try fileManager.contentsOfDirectory(atPath: child.path) } catch { return "its contents cannot be read" }
        let present = Set(top)
        let shared = sharedCaches.contains(child.lastPathComponent)
        if !shared, top.contains(where: { !entries.contains($0) }) {
            return "it holds something Xcode did not write"
        }
        if let refusal = entriesRefusal(in: child, names: top, uid: uid) { return refusal }
        if shared { return nil }
        let built = present.contains("Build")
        let resolved = present.contains("SourcePackages")
        if built {
            let build = child.appendingPathComponent("Build", isDirectory: true)
            guard let buildEntry = lstatEntry(build), buildEntry.isDirectory else { return "Build is not a folder" }
            let outputs: [String]
            do { outputs = try fileManager.contentsOfDirectory(atPath: build.path) } catch { return "Build cannot be read" }
            if outputs.contains(where: { !buildChildren.contains($0) && $0 != ".DS_Store" }) {
                return "Build holds something Xcode did not write"
            }
            guard outputs.contains(where: { lstatEntry(build.appendingPathComponent($0, isDirectory: true))?.isDirectory == true }) else {
                return "Build holds none of Xcode's output folders"
            }
        }
        if resolved {
            let packages = child.appendingPathComponent("SourcePackages", isDirectory: true)
            guard let packagesEntry = lstatEntry(packages), packagesEntry.isDirectory else { return "SourcePackages is not a folder" }
            let stores: [String]
            do { stores = try fileManager.contentsOfDirectory(atPath: packages.path) } catch { return "SourcePackages cannot be read" }
            if stores.contains(where: { !sourcePackageChildren.contains($0) }) {
                return "SourcePackages holds something SwiftPM did not write"
            }
        }
        if present.contains("info.plist"), let refusal = workspacePathRefusal(at: child, fileManager: fileManager) {
            return refusal
        }
        if built { return present.contains("info.plist") ? nil : "no info.plist beside Build" }
        if resolved, present.contains("Logs"),
           lstatEntry(child.appendingPathComponent("SourcePackages/workspace-state.json")) != nil {
            return nil
        }
        return "nothing here says Xcode built or resolved a project"
    }

    /// Why a root is not DerivedData that `xcodebuild -derivedDataPath` wrote,
    /// or nil.  Stricter than a project folder, because a staged root is
    /// wherever a seat put it: its `info.plist` must name the workspace, and
    /// `Logs` or `Index.noindex` must sit beside `Build`.
    static func buildRootRefusal(at root: URL, fileManager: FileManager = .default, uid: uid_t = getuid()) -> String? {
        if let refusal = folderRefusal(root, uid: uid) { return refusal }
        let top: [String]
        do { top = try fileManager.contentsOfDirectory(atPath: root.path) } catch { return "its contents cannot be read" }
        if top.contains(where: { !entries.contains($0) }) { return "it holds something Xcode did not write" }
        if let refusal = entriesRefusal(in: root, names: top, uid: uid) { return refusal }
        let present = Set(top)
        let build = root.appendingPathComponent("Build", isDirectory: true)
        guard let buildEntry = lstatEntry(build), buildEntry.isDirectory else { return "Build is not a folder" }
        guard !present.isDisjoint(with: caches) else { return "no Xcode cache sits beside Build" }
        let outputs: [String]
        do { outputs = try fileManager.contentsOfDirectory(atPath: build.path) } catch { return "Build cannot be read" }
        if outputs.contains(where: { !buildChildren.contains($0) && $0 != ".DS_Store" }) {
            return "Build holds something Xcode did not write"
        }
        guard outputs.contains(where: { lstatEntry(build.appendingPathComponent($0, isDirectory: true))?.isDirectory == true }) else {
            return "Build holds none of Xcode's output folders"
        }
        guard ["Logs", "Index.noindex"].contains(where: { lstatEntry(root.appendingPathComponent($0, isDirectory: true))?.isDirectory == true }) else {
            return "neither Logs nor Index.noindex sits beside Build"
        }
        if present.contains("SourcePackages") {
            let packages = root.appendingPathComponent("SourcePackages", isDirectory: true)
            guard let packagesEntry = lstatEntry(packages), packagesEntry.isDirectory else { return "SourcePackages is not a folder" }
            let stores: [String]
            do { stores = try fileManager.contentsOfDirectory(atPath: packages.path) } catch { return "SourcePackages cannot be read" }
            if stores.contains(where: { !sourcePackageChildren.contains($0) }) {
                return "SourcePackages holds something SwiftPM did not write"
            }
        }
        return workspacePathRefusal(at: root, fileManager: fileManager)
    }

    /// Xcode writes `info.plist` in a project folder with the workspace it
    /// built.  A folder without that is not positively Xcode's.
    static func workspacePathRefusal(at folder: URL, fileManager: FileManager) -> String? {
        let infoPlist = folder.appendingPathComponent("info.plist", isDirectory: false)
        guard let entry = lstatEntry(infoPlist), entry.isRegularFile, entry.size <= infoPlistMaxBytes else {
            return "info.plist is not a small plain file"
        }
        guard let data = fileManager.contents(atPath: infoPlist.path),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any],
              let workspace = plist["WorkspacePath"] as? String,
              !workspace.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return "info.plist does not read as Xcode's"
        }
        return nil
    }

    // MARK: - What the questions read

    private struct Entry {
        let mode: mode_t
        let uid: uid_t
        let device: dev_t
        let size: off_t
        var isDirectory: Bool { mode & S_IFMT == S_IFDIR }
        var isRegularFile: Bool { mode & S_IFMT == S_IFREG }
        var isSymbolicLink: Bool { mode & S_IFMT == S_IFLNK }
    }

    /// `lstat`, so a link is seen as a link and never followed.
    private static func lstatEntry(_ url: URL) -> Entry? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return Entry(mode: info.st_mode, uid: info.st_uid, device: info.st_dev, size: info.st_size)
    }

    /// A real folder of this user's that is not a mount point.
    private static func folderRefusal(_ url: URL, uid: uid_t) -> String? {
        guard let own = lstatEntry(url) else { return "it cannot be read" }
        guard own.isDirectory else { return "it is not a real folder" }
        guard own.uid == uid else { return "it belongs to someone else" }
        guard let parent = lstatEntry(url.deletingLastPathComponent()) else { return "its parent cannot be read" }
        guard parent.device == own.device else { return "it is a mount point" }
        return nil
    }

    /// Every named entry of `url` is this user's, and none is a link.
    private static func entriesRefusal(in url: URL, names: [String], uid: uid_t) -> String? {
        for name in names {
            guard let entry = lstatEntry(url.appendingPathComponent(name)) else { return "an entry of it cannot be read" }
            if entry.isSymbolicLink { return "it holds a link" }
            if entry.uid != uid { return "it holds another owner's entry" }
        }
        return nil
    }
}
