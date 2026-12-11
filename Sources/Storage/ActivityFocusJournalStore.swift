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

    /// What the journal file on disk turned out to hold.
    ///
    /// A missing file and an unreadable file are not the same thing, and
    /// they are kept apart on purpose.  A missing file says nothing was
    /// ever recorded.  An unreadable file may name changes that were never
    /// put back, so it must not be treated as an empty journal.
    enum Contents: Equatable {
        /// There is no journal file:  nothing has been recorded.
        case missing
        /// The file holds a journal.
        case journal(ActivityFocus.Journal)
        /// The file is there but could not be read or parsed.  It says
        /// nothing about what was changed, and it must not be treated as an
        /// empty journal.
        case unreadable(reason: String)
    }

    /// The journal as it was read, and what became of the file behind it.
    struct Loaded: Equatable {
        /// The journal to hand the controller.
        var journal: ActivityFocus.Journal
        /// True when the file was there and could not be read.
        var isUnreadable: Bool
    }

    /// Reads the journal file and says what it was.
    func contents() -> Contents {
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        do {
            let data = try Data(contentsOf: url)
            let journal = try JSONDecoder().decode(ActivityFocus.Journal.self, from: data)
            return .journal(journal)
        } catch {
            return .unreadable(
                reason: "the journal could not be read: \(error.localizedDescription)"
            )
        }
    }

    /// The journal to hand the controller.
    ///
    /// A missing file is an empty journal:  nothing has been recorded, so
    /// there is nothing to put back.  A file that cannot be read is not an
    /// empty journal:  it may name changes that were never put back, so the
    /// controller is told and refuses to change anything until the file is
    /// dealt with.
    func load() -> Loaded {
        switch contents() {
        case .missing:
            return Loaded(
                journal: ActivityFocus.Journal(bootID: ActivityFocusJournalStore.currentBootID, entries: []),
                isUnreadable: false
            )
        case .journal(let journal):
            return Loaded(journal: journal, isUnreadable: false)
        case .unreadable:
            return Loaded(
                journal: ActivityFocus.Journal(bootID: ActivityFocusJournalStore.currentBootID, entries: []),
                isUnreadable: true
            )
        }
    }

    /// Saves the journal.
    ///
    /// The file is written beside the journal and moved into place, so the
    /// journal on disk is never a partial write.  It returns nil when the
    /// journal reached the disk and the reason when it did not, because a
    /// journal that could not be saved stops the change it was meant to
    /// record.
    @discardableResult
    func save(_ journal: ActivityFocus.Journal) -> String? {
        guard journal.bootID != ActivityFocus.unknownBootID else {
            return "the boot could not be identified, so the journal was not written"
        }
        let folder = url.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        } catch {
            return "the journal folder could not be created: \(error.localizedDescription)"
        }
        guard let data = try? JSONEncoder().encode(journal) else {
            return "the journal could not be encoded"
        }
        let temporary = folder.appendingPathComponent("focus-journal.json.new")
        try? FileManager.default.removeItem(at: temporary)
        do {
            try data.write(to: temporary)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return "the journal could not be written: \(error.localizedDescription)"
        }
        do {
            try FileManager.default.setAttributes(
                [.posixPermissions: NSNumber(value: 0o600)],
                ofItemAtPath: temporary.path
            )
        } catch {
            // The journal names the processes Focus touched, so it does not
            // go into place unless it is private.
            try? FileManager.default.removeItem(at: temporary)
            return "the journal could not be made private: \(error.localizedDescription)"
        }
        // The file is put in place as the last thing that happens, so a
        // crash before it leaves the previous journal and a stray temporary
        // file rather than a half-written record.
        //
        // The first journal has nothing to replace, and a replace against a
        // file that is not there fails, so it is moved instead.
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                _ = try FileManager.default.replaceItemAt(url, withItemAt: temporary)
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            return "the journal could not be put in place: \(error.localizedDescription)"
        }
        return nil
    }

    /// The boot this machine is in.
    ///
    /// The boot time is the only identifier of a boot that is stable across
    /// the app's own restarts and different across a restart of the machine.
    ///
    /// It reads "unknown" when the boot time could not be read, and
    /// "unknown" is not an identification:  a journal that cannot be tied to
    /// a verified boot is never restored and never extended.
    static var currentBootID: String {
        var info = timeval()
        var size = MemoryLayout<timeval>.stride
        var name: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        let result = name.withUnsafeMutableBufferPointer { buffer -> Int32 in
            guard let base = buffer.baseAddress else { return -1 }
            return sysctl(base, UInt32(buffer.count), &info, &size, nil, 0)
        }
        guard result == 0 else { return ActivityFocus.unknownBootID }
        return "\(info.tv_sec)"
    }
}
