import Darwin
import Foundation

/// Where the Activity Focus journal lives on disk.
///
/// The journal is the record of what this session changed and has not undone,
/// so it has to survive a crash and it has to be private:  it names the
/// processes Focus touched.  It sits beside the history store, in the app's
/// own application support folder, at mode 0600, and it is written by
/// replacing the file rather than by editing it in place, so a crash never
/// leaves half a record behind.
///
/// The journal belongs to one boot.  A journal left over from a previous boot
/// is not restored:  the pids in it mean nothing after a restart, and the
/// start times they carry cannot be matched against a new process table.
struct ActivityFocusJournalStore {
    /// The file the journal is kept in.
    static let defaultURL = URL(fileURLWithPath: NSHomeDirectory())
        .appendingPathComponent("Library/Application Support/HogHunter")
        .appendingPathComponent("focus-journal.json")

    /// Where the journal is read from and written to.
    var url: URL

    init(url: URL = ActivityFocusJournalStore.defaultURL) {
        self.url = url
    }

    /// The journal as it stands on disk.
    ///
    /// A file that cannot be read, or that holds something that is not a
    /// journal, is treated as an empty journal rather than as a crash:  a
    /// journal that cannot be parsed says nothing about what was changed, and
    /// refusing to start would leave a process changed with no way back.
    func load() -> ActivityFocus.Journal {
        guard let data = try? Data(contentsOf: url),
              let journal = try? JSONDecoder().decode(ActivityFocus.Journal.self, from: data)
        else {
            return ActivityFocus.Journal(bootID: ActivityFocusJournalStore.currentBootID, entries: [])
        }
        return journal
    }

    /// Saves the journal.
    ///
    /// The file is written beside the journal and moved into place, so the
    /// journal on disk is never a partial write.
    func save(_ journal: ActivityFocus.Journal) {
        let folder = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(journal) else { return }
        let temporary = folder.appendingPathComponent("focus-journal.json.new")
        try? FileManager.default.removeItem(at: temporary)
        guard (try? data.write(to: temporary)) != nil else { return }
        try? FileManager.default.setAttributes(
            [.posixPermissions: NSNumber(value: 0o600)],
            ofItemAtPath: temporary.path
        )
        // The file is put in place as the last thing that happens, so a
        // crash before it leaves the previous journal and a stray temporary
        // file rather than a half-written record.
        //
        // The first journal has nothing to replace, and a replace against a
        // file that is not there fails, so it is moved instead.
        if FileManager.default.fileExists(atPath: url.path) {
            _ = try? FileManager.default.replaceItemAt(url, withItemAt: temporary)
        } else {
            try? FileManager.default.moveItem(at: temporary, to: url)
        }
    }

    /// The boot this machine is in.
    ///
    /// The boot time is the only identifier of a boot that is stable across
    /// the app's own restarts and different across a restart of the machine.
    static var currentBootID: String {
        var info = timeval()
        var size = MemoryLayout<timeval>.stride
        var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        let result = name.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sysctl(base, UInt32(buffer.count), &info, &size, nil, 0)
        }
        guard result == 0 else { return "unknown" }
        return "\(info.tv_sec)"
    }
}
