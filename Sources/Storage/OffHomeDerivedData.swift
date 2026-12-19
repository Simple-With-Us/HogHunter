import Foundation

/// The DerivedData this Mac keeps off the home volume, and what must be true
/// of a folder there before the Disk Cleaner lists it (HH-285).
///
/// The cleaner refused every path on another volume, because the external disk
/// carries the lanes and the fleet's working copies.  So two folders that fill
/// with build output were a hand clean each time: the folder Xcode's Locations
/// setting names for DerivedData, on the external volume, and the roots seats
/// stage under `/Volumes/External/mm-dd`.  Both are offered row by row, off by
/// default, and each row is asked again at the clean.  The unattended regimen
/// keeps to the home volume; these folders are its `xcode-artifacts` rule's.
enum OffHomeDerivedData {
    /// Where seats stage the DerivedData of verify builds (December 11, 2026).
    static let stagedRootPath = "/Volumes/External/mm-dd"
    static var stagedRoot: URL { URL(fileURLWithPath: stagedRootPath, isDirectory: true) }

    static let xcodePreferencesPath = "Library/Preferences/com.apple.dt.Xcode.plist"
    static let settingKey = "IDECustomDerivedDataLocation"
    static let defaultPath = "Library/Developer/Xcode/DerivedData"
    static let preferencesMaxBytes = 4 * 1024 * 1024

    /// The physical path, as `realpath(3)` gives it.  Foundation's resolver may
    /// shorten `/private/tmp` back to `/tmp`, which would hide a link.
    static func physicalPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// The folder Xcode's Locations setting names for DerivedData, read from
    /// Xcode's preferences file with no process, because under load a
    /// `defaults read` can wait longer than a scan has.
    static func readSetting(in home: URL) -> String? {
        let preferences = home.appendingPathComponent(xcodePreferencesPath, isDirectory: false)
        var info = stat()
        guard lstat(preferences.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size <= preferencesMaxBytes,
              let data = FileManager.default.contents(atPath: preferences.path),
              let plist = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any] else {
            return nil
        }
        return plist[settingKey] as? String
    }

    /// The setting's folder, when it is an absolute path other than the default
    /// folder.  No setting, a relative path, a value holding NUL and a file
    /// that does not read all mean the default folder, which the Developer
    /// Junk list already has.
    static func settingFolder(setting: String?, home: URL) -> URL? {
        guard let setting else { return nil }
        let trimmed = setting.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !trimmed.contains("\0") else { return nil }
        // The folder is kept exactly as the setting names it.  `standardizingPath`
        // shortens `/private/var` back to the `/var` link on a Mac, and a root
        // whose path runs through a link is refused, so a real folder under
        // `/var` would be refused for a path nobody chose.  The default folder
        // is compared physically, so `..` and a link standing in for it still
        // answer the same.
        let fallback = home.appendingPathComponent(defaultPath, isDirectory: true)
        if let physical = physicalPath(trimmed), let fallbackPhysical = physicalPath(fallback.path),
           physical == fallbackPhysical {
            return nil
        }
        return URL(fileURLWithPath: trimmed, isDirectory: true)
    }

    /// Why a root off the home volume is not read, or nil.  It is a folder no
    /// rule of this cleaner had read before, so every answer here is a thing
    /// that must be true of a folder of build output: the path is the real one
    /// with no link in it, a folder of this user's that is not a mount point,
    /// on a local disk, outside the lanes, the checkouts, the apps and every
    /// `.muse` folder.
    static func rootRefusal(at root: URL, uid: uid_t = getuid(),
                            mounts: [MountedDriveMountRecord] = MountedDriveStore.cachedMountRecords()) -> String? {
        let path = root.path
        var info = stat()
        guard lstat(path, &info) == 0 else { return "it cannot be read" }
        // The link question is asked first: a link is not a folder of its own,
        // so reading its mode first would answer "not a real folder" for every
        // root that is reached through one.
        if physicalPath(path) != path { return "its path runs through a link" }
        if info.st_mode & S_IFMT != S_IFDIR { return "it is not a real folder" }
        if info.st_uid != uid { return "it belongs to someone else" }
        var parent = stat()
        guard lstat((path as NSString).deletingLastPathComponent, &parent) == 0 else { return "its parent cannot be read" }
        if parent.st_dev != info.st_dev { return "it is a mount point" }
        if let refusal = volumeRefusal(path, mounts: mounts) { return refusal }
        if liesInFleetTree(path) { return "it lies in a tree that holds the fleet's work" }
        return nil
    }

    /// Why this path is not on a local disk, or nil (the engine's
    /// `_volume_refusal`).  The mount whose point is the longest prefix of the
    /// path is the volume the path is on: macOS lists a local disk with the
    /// `local` flag and says no such thing for an SMB or NFS share.  A path no
    /// mount names is refused too.  The table is read and never the path, so
    /// nothing here waits on a network disk.
    static func volumeRefusal(_ path: String, mounts: [MountedDriveMountRecord]) -> String? {
        let target = path.lowercased()
        var best: MountedDriveMountRecord?
        var bestPoint = ""
        for mount in mounts {
            let point = mount.path.lowercased()
            let under = point == "/" ? "/" : point + "/"
            guard target == point || target.hasPrefix(under) else { continue }
            if best == nil || point.count > bestPoint.count {
                best = mount
                bestPoint = point
            }
        }
        guard let best else { return "its volume is not in the mount table" }
        return best.isLocal ? nil : "it is on a network volume"
    }

    /// `apps` and `Code` are the lanes and the checkouts, on either volume, and
    /// a `.muse` folder holds other seats' live work.  Asked of a real path,
    /// so a link cannot carry a folder out of one of these trees in name only.
    static func liesInFleetTree(_ physicalPath: String) -> Bool {
        let parts = physicalPath.split(separator: "/").map { $0.lowercased() }
        return parts.contains(".muse") || parts.contains("apps") || parts.contains("code")
    }
}
