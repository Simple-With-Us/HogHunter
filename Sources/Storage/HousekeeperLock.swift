import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// The mkdir-based housekeeper lock, mirrored from the Python reclaim engine.
///
/// Why this exists
/// ---------------
/// `scripts/vacuum/lock.py` owns the original: it creates
/// `~/.claude-disk-janitor/.housekeeper.lock` as a *directory*, treats a lock
/// older than two hours as stale, and treats `HOUSEKEEPER_LOCK_OWNER=1` as
/// re-entrancy.  `~/apps/mac-auto-cleanup.sh` uses the same directory with the
/// same staleness rule, and the comment there says why:
///
/// > would make both children exit 0 with "peer holds lock" -- cleanup would
/// > silently never
///
/// So the lock is deliberate mutual exclusion.  The in-app regimen calls
/// `DiskCleaner` directly in Swift, which means it would otherwise reclaim
/// while a Python tick is reclaiming, and the two would fight over the same
/// files.  This is the Swift side of the same lock, so the two never run at
/// the same time.
///
/// The two implementations have to agree on the path, the staleness window,
/// the re-entrancy token, and the "only remove a lock you took" rule.
///
/// The owner file
/// --------------
/// The lock directory on disk does not say who is holding it.  When a tick is
/// killed hard -- `os._exit` skips `finally` and `atexit` -- the directory
/// survived and every tick after it reported "peer holds lock" until the two
/// hour stale window expired.  That is why the vacuum had not completed a
/// tick in six days.
///
/// Both sides now write an *owner file* beside the lock directory, naming the
/// pid that holds it.  A holder whose pid is gone is taken over at once
/// instead of after the stale window.  The owner file is a sibling and not a
/// file inside the lock directory, because `mac-auto-cleanup.sh` releases the
/// lock with a plain `rmdir`, and `rmdir` refuses a directory with anything
/// in it.
///
/// The mutation guard
/// ------------------
/// The owner file makes a *dead* holder recoverable.  The guard is what makes
/// a *racing* holder impossible.  The same housekeeper protocol is written in
/// four places -- this file, `scripts/vacuum/lock.py`, and AFC's
/// `mac-auto-cleanup.sh` and `mac-resource-watch.py` -- so all four hold the
/// SAME guard: a plain file beside the lock directory, named
/// `.housekeeper.lock.guard`, taken with an exclusive `flock`.
///
/// The guard is held across the whole critical section: the ownership check,
/// the stale takeover, the removal, the `mkdir`, the owner-file publication,
/// and every release path.  Two reclaimers that both decide to take a stale
/// lock over cannot interleave inside it, and a release cannot slip between
/// its own ownership check and its removal.
///
/// The guard file is NEVER deleted.  Deleting it would split the flock: two
/// processes could each hold a different inode and both believe they hold the
/// guard.
final class HousekeeperLock {
    /// Where the lock lives when nothing else is injected.
    static let defaultPath = "~/.claude-disk-janitor/.housekeeper.lock"

    /// A lock older than this was left behind by a process that died.
    static let defaultStaleMinutes: Double = 120

    /// The default lock path with `~` expanded.
    static var defaultPathURL: URL {
        URL(fileURLWithPath: (defaultPath as NSString).expandingTildeInPath, isDirectory: true)
    }

    /// What an acquire attempt found.
    enum Outcome: String {
        /// This process holds the lock.
        case acquired
        /// Another process holds it, and it is not stale.
        case heldByPeer = "held by peer"
        /// The lock directory or its mutation guard could not be opened or created.
        case unavailable
    }

    /// The identity of a directory, including creation time in case an inode is reused.
    ///
    /// Renaming the directory preserves its identity.  A delayed release
    /// checks this before touching a path that may now hold a peer's lock.
    private struct FileIdentity: Equatable {
        let device: UInt64
        let inode: UInt64
        let birthSeconds: Int
        let birthNanoseconds: Int

        init(_ info: stat) {
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
            birthSeconds = info.st_birthtimespec.tv_sec
            birthNanoseconds = info.st_birthtimespec.tv_nsec
        }
    }

    private let path: URL
    private let staleInterval: TimeInterval
    private let fileManager: FileManager
    private var ownsLock = false
    /// The identity of the lock directory this process created.
    private var lockIdentityAtAcquire: FileIdentity?

    init(path: URL = HousekeeperLock.defaultPathURL,
         staleMinutes: Double = HousekeeperLock.defaultStaleMinutes,
         fileManager: FileManager = .default) {
        self.path = path
        self.staleInterval = staleMinutes * 60
        self.fileManager = fileManager
    }

    /// The identity file that sits beside the lock directory.
    ///
    /// It has to be a sibling, not a file inside the lock directory, because
    /// `mac-auto-cleanup.sh` releases the lock with a plain `rmdir` and
    /// `rmdir` refuses a directory with anything in it.
    var ownerPath: URL {
        path.deletingLastPathComponent()
            .appendingPathComponent(path.lastPathComponent + ".owner")
    }

    /// The mutation guard that sits beside the lock directory.
    ///
    /// It is a sibling for the same reason the owner file is one, and it is
    /// the same file the Python lock and AFC's scripts take.
    var guardPath: URL {
        path.deletingLastPathComponent()
            .appendingPathComponent(path.lastPathComponent + ".guard")
    }

    /// True when this process is already the lock owner.
    ///
    /// The Python lock sets `HOUSEKEEPER_LOCK_OWNER=1` for its children so a
    /// parent does not deadlock its own subprocesses, and the Swift side has
    /// to honor the same token.
    ///
    /// `getenv` rather than `ProcessInfo.processInfo.environment`, because
    /// that property is a snapshot taken when the process started: a token
    /// set after launch would be invisible through it, and the answer has to
    /// be true now, not only true at launch.
    static var isReentrantOwner: Bool {
        guard let value = getenv("HOUSEKEEPER_LOCK_OWNER") else { return false }
        return String(cString: value) == "1"
    }

    /// Take the lock, distinguish a peer from an unavailable lock path.
    ///
    /// A lock that exists but is older than the stale window belongs to a
    /// process that died, so it is taken over.  A lock that exists and is
    /// fresh belongs to a peer, and the caller has to wait its turn -- unless
    /// the peer is demonstrably gone, in which case it is taken over at once
    /// rather than after the stale window.
    @discardableResult
    func acquire() -> Outcome {
        if HousekeeperLock.isReentrantOwner {
            // Already the owner: the token says so, so do not touch the
            // directory and do not take responsibility for removing it.
            return .acquired
        }

        // The guard is held across the whole critical section: the
        // ownership check, the stale takeover, the removal, the `mkdir` and
        // the owner-file publication.  Two reclaimers that both decide to
        // take the same stale lock over cannot interleave inside it.
        guard let guardHandle = HousekeeperLock.acquireGuard(at: guardPath) else { return .unavailable }
        defer { HousekeeperLock.releaseGuard(guardHandle) }

        var outcome = createLockDirectory()
        if outcome == .heldByPeer {
            guard isStale || isOwnerGone else { return .heldByPeer }
            guard takeOverStaleLock() else { return .heldByPeer }
            outcome = createLockDirectory()
        }
        guard outcome == .acquired else { return outcome }
        ownsLock = true
        lockIdentityAtAcquire = identity(at: path)
        writeOwnerFile()
        return .acquired
    }

    /// Give the lock back.
    ///
    /// Only a lock this process took is removed.  A peer's lock is left
    /// exactly as it was found.
    /// False when the caller should keep this instance for a later retry.
    @discardableResult
    func release(waitForGuard: Bool = true) -> Bool {
        guard ownsLock else { return true }
        // The guard is held across the ownership check and the removal, so
        // a takeover cannot slip between them and lose its lock.  Keep our
        // ownership on failure so an explicit retry or deinit can release it.
        guard let guardHandle = HousekeeperLock.acquireGuard(at: guardPath, wait: waitForGuard) else { return false }
        defer { HousekeeperLock.releaseGuard(guardHandle) }
        var info = stat()
        if lstat(path.path, &info) != 0 {
            guard errno == ENOENT else { return false }
            ownsLock = false
            return true
        }
        guard let expected = lockIdentityAtAcquire else { return false }
        guard (info.st_mode & S_IFMT) == S_IFDIR, FileIdentity(info) == expected else {
            // A peer may have taken over while release was waiting to retry.
            ownsLock = false
            return true
        }
        // The lock DIRECTORY goes first and the owner file second.  The
        // other order strands the lock: if the directory removal fails
        // after the owner file is gone, the lock is there with nobody
        // owning it, and nothing can take it over until the whole stale
        // window has passed.
        guard removeLockDirectory() else { return false }
        removeOwnerFile()
        ownsLock = false
        return true
    }

    deinit {
        release()
    }

    // MARK: - The mutation guard

    /// One process's handle on the mutation guard of one lock.
    private final class GuardHandle {
        let key: String
        let fd: Int32
        /// The process that opened the descriptor.
        ///
        /// A forked child inherits the table, and the descriptors in it
        /// belong to the parent.  The child has to open its own, or it
        /// would take the parent's guard without ever asking for it.
        let pid: pid_t
        var depth: Int

        init(key: String, fd: Int32, pid: pid_t) {
            self.key = key
            self.fd = fd
            self.pid = pid
            self.depth = 0
        }
    }

    /// The guards this process holds, by path.
    ///
    /// The handle is kept rather than reopened, because `flock` belongs to
    /// the open file description: a second descriptor on the same file is a
    /// second lock, and taking it while this process already holds the first
    /// would deadlock the process against itself.
    private static var guardHandles: [String: GuardHandle] = [:]
    private static let guardTable = NSLock()

    /// Take the mutation guard for a lock.
    ///
    /// The guard is re-entrant inside one process: taking it again while
    /// this process already holds it does not block, and it is let go only
    /// when the last holder releases it.  Nothing that needs the guard is
    /// ever waited for while the guard is held, so it cannot deadlock.
    private static func acquireGuard(at guardPath: URL, wait: Bool = true) -> GuardHandle? {
        #if canImport(Darwin)
        let key = guardPath.path
        if wait {
            guardTable.lock()
        } else if !guardTable.try() {
            return nil
        }
        defer { guardTable.unlock() }
        if let existing = guardHandles[key], existing.pid == getpid() {
            existing.depth += 1
            return existing
        }
        try? FileManager.default.createDirectory(at: guardPath.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        // The guard file is never deleted.  Deleting it would split the
        // flock, and two processes could each hold a different inode and
        // both believe they hold the guard.
        let fd = retryInterruptedGuardCall { open(guardPath.path, O_RDWR | O_CREAT, 0o600) }
        guard fd >= 0 else { return nil }
        let mode = wait ? LOCK_EX : LOCK_EX | LOCK_NB
        let result = retryInterruptedGuardCall { flock(fd, mode) }
        guard result == 0 else {
            close(fd)
            return nil
        }
        let handle = GuardHandle(key: key, fd: fd, pid: getpid())
        handle.depth = 1
        guardHandles[key] = handle
        return handle
        #else
        return nil
        #endif
    }

    /// A signal can interrupt either syscall while the guard is still usable.
    /// Retry only those interruptions, and keep repeated interruptions bounded.
    private static func retryInterruptedGuardCall(_ operation: () -> Int32) -> Int32 {
        for _ in 0..<3 {
            let result = operation()
            if result >= 0 || errno != EINTR { return result }
        }
        return -1
    }

    /// Let the guard go, and close the descriptor when nobody holds it.
    private static func releaseGuard(_ handle: GuardHandle?) {
        #if canImport(Darwin)
        guard let handle else { return }
        guard handle.pid == getpid() else { return }
        guardTable.lock()
        defer { guardTable.unlock() }
        handle.depth -= 1
        guard handle.depth <= 0 else { return }
        handle.depth = 0
        _ = flock(handle.fd, LOCK_UN)
        guardHandles.removeValue(forKey: handle.key)
        close(handle.fd)
        #endif
    }

    // MARK: - Internals

    private func createLockDirectory() -> Outcome {
        // Opening the mutation guard already creates the parent.  With
        // intermediate directories disabled, mkdir fails if the lock exists.
        do {
            try fileManager.createDirectory(at: path, withIntermediateDirectories: false)
            return .acquired
        } catch let error as CocoaError where error.code == .fileWriteFileExists {
            var info = stat()
            guard lstat(path.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else {
                return .unavailable
            }
            return .heldByPeer
        } catch {
            return .unavailable
        }
    }

    /// The device and inode of a path, when it can be read.
    private func identity(at url: URL) -> FileIdentity? {
        #if canImport(Darwin)
        var info = stat()
        guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return FileIdentity(info)
        #else
        return nil
        #endif
    }

    /// True when the directory at a path is the lock this process took.
    private func isOurLock(at url: URL) -> Bool {
        guard let ours = lockIdentityAtAcquire else { return false }
        guard let theirs = identity(at: url) else { return false }
        return theirs == ours
    }

    /// True when the lock is older than the stale window.
    ///
    /// A lock whose modification date cannot be read is treated as stale: it
    /// is more likely to be a leftover than a live peer, and the Python lock
    /// treats an unreadable lock the same way.
    private var isStale: Bool {
        isStale(at: path)
    }

    private func isStale(at url: URL) -> Bool {
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let modified = attributes[.modificationDate] as? Date else {
            return true
        }
        return Date().timeIntervalSince(modified) > staleInterval
    }

    /// Clear a stale lock so the caller can create a fresh one.
    ///
    /// Checking that the lock is stale and then removing it is two steps, and
    /// two reclaimers can interleave them: both see the stale lock, one
    /// removes it and creates a fresh one, and the other then removes that
    /// fresh, empty lock and creates its own, so both believe they hold it.
    /// Removing is therefore a rename, which only one caller can win: the
    /// stale directory is moved aside under a name no one else uses, and a
    /// caller that finds nothing to move lost the race and backs off.
    ///
    /// The rename acts on whatever is at the path at that instant.  When a
    /// peer had already replaced the stale lock, that is the peer's fresh
    /// lock, and it is put back rather than removed.
    private func takeOverStaleLock() -> Bool {
        // The owner file is read before the move, because the move is what
        // decides the race and the file is only removed when it still names
        // the dead holder we found.
        let deadOwner = ownerRecord()
        let deadOwnerPid = deadOwner?.pid
        // The moved-aside name is derived from the lock path, so it works
        // for any lock path and not only for the production one.
        let aside = path.deletingLastPathComponent()
            .appendingPathComponent("\(path.lastPathComponent).stale-\(UUID().uuidString)",
                                     isDirectory: true)
        do {
            try fileManager.moveItem(at: path, to: aside)
        } catch {
            return false
        }
        guard currentOwnerPid() == deadOwnerPid else {
            // The owner file names somebody else now.  A new holder took over
            // between our read and our move, so what we moved aside is that
            // holder's lock.  Put it back.
            putBack(aside)
            return false
        }
        // The moved lock is free to take when it is old enough, or when the
        // holder we found is gone.  The second case is not a rare one: a tick
        // killed a minute ago leaves a *fresh* directory behind, and the age
        // rule alone would refuse it, which is the wedge this whole change
        // exists to undo.
        let movedIsStale = isStale(at: aside)
        // The holder we found is gone when its pid is dead, or when that pid
        // now names a different process.  The start token is what tells the
        // two apart, and it is the same rule every implementation applies.
        let ownerIsGone = deadOwner.map { ownerRecordIsGone($0, lockURL: aside) } ?? false
        guard movedIsStale || ownerIsGone else {
            // Someone else's fresh lock, held by a live process.  Put it back.
            putBack(aside)
            return false
        }
        // Only the stale directory is gone, and only when it is empty, as the
        // Python side's `rmdir` would.
        if let contents = try? fileManager.contentsOfDirectory(atPath: aside.path), contents.isEmpty {
            try? fileManager.removeItem(at: aside)
            // The owner file belongs to the holder we just moved aside.  It is
            // removed only when it still names that same pid, so a new
            // holder's own file is never taken away.  It goes after the
            // directory, because a lock with no owner file is a lock that
            // nothing can take over until the whole stale window has passed.
            if let deadOwnerPid {
                removeOwnerFile(naming: deadOwnerPid)
            }
        } else {
            putBack(aside)
            return false
        }
        return true
    }

    /// Remove the lock directory, but only when it is still the one this
    /// process took.
    ///
    /// The directory is moved aside first, because a check and a removal are
    /// two steps and a takeover can slip between them: the check says "this
    /// is the lock I took", a new holder replaces the path with its own
    /// lock, and the removal then takes the NEW holder's lock away while
    /// that holder goes on believing it holds the lock.  Moving the
    /// directory aside is one decision, and what lands there is whatever
    /// was at the path, so it goes back untouched when it turns out not to
    /// be ours.
    ///
    /// The Python side uses `rmdir`, which also refuses a non-empty
    /// directory.  Matching that matters: the lock is a marker, and a
    /// directory with contents in it is not the marker we made.
    private func removeLockDirectory() -> Bool {
        let aside = path.deletingLastPathComponent()
            .appendingPathComponent("\(path.lastPathComponent).release-\(UUID().uuidString)",
                                     isDirectory: true)
        guard HousekeeperLock.moveExclusive(path, aside) else { return false }
        guard isOurLock(at: aside),
              let contents = try? fileManager.contentsOfDirectory(atPath: aside.path),
              contents.isEmpty else {
            // Not ours, or not the empty marker we made: put it back exactly
            // as it was.
            HousekeeperLock.moveExclusive(aside, path)
            return false
        }
        try? fileManager.removeItem(at: aside)
        return true
    }

    /// Return a directory that was moved aside to the lock path.
    ///
    /// The move refuses when the path is already taken, and that is the case
    /// to leave alone: a third caller created a lock in the instant the path
    /// was empty, and putting this one back would mean replacing theirs.  So
    /// a failed put-back changes nothing.  The moved directory stays beside
    /// the lock under its `.stale-` name and is never deleted, because it
    /// may be a live peer's lock.
    ///
    /// The refusal has to be atomic.  `FileManager.moveItem` checks that the
    /// destination is free and then renames, so a peer that takes the path in
    /// between is replaced instead of refused, and the replacement is silent:
    /// the peer goes on believing it holds the lock while this one sweeps at
    /// the same time.  macOS's `renameatx_np` with `RENAME_EXCL` makes the
    /// move and the refusal one decision, so there is no window for a peer to
    /// slip into.
    private func putBack(_ aside: URL) {
        #if canImport(Darwin)
        _ = HousekeeperLock.moveExclusive(aside, path)
        #else
        do {
            try fileManager.moveItem(at: aside, to: path)
        } catch {
            // Deliberately nothing: see above.
        }
        #endif
    }

    /// Move a directory onto a path that must be free, atomically.
    ///
    /// Returns false when the destination is already taken, and nothing is
    /// changed: the source stays where it is and the destination is left
    /// exactly as it was.  The check and the move are one decision, so a peer
    /// that takes the destination a moment later is refused rather than
    /// replaced.
    static func moveExclusive(_ source: URL, _ destination: URL) -> Bool {
        #if canImport(Darwin)
        let renameExcl: UInt32 = 0x00000004
        return source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                renameatx_np(AT_FDCWD, sourcePath, AT_FDCWD, destinationPath, renameExcl) == 0
            }
        }
        #else
        if FileManager.default.fileExists(atPath: destination.path) {
            return false
        }
        do {
            try FileManager.default.moveItem(at: source, to: destination)
            return true
        } catch {
            return false
        }
        #endif
    }

    /// The owner record, when the file holds one this protocol publishes.
    ///
    /// The shape is checked rather than coerced: the owner file is shared
    /// state that any process can write, and a record this side calls
    /// malformed while another implementation calls it usable leaves the
    /// fleet with conflicting ownership decisions about one lock.
    struct OwnerRecord {
        let pid: Int32
        let host: String
        let acquiredAt: Double
        let lock: String
        let start: String
    }

    /// The exact shape of an owner record.
    ///
    /// This protocol is written in four places -- this file,
    /// `scripts/vacuum/lock.py`, and AFC's `mac-auto-cleanup.sh` and
    /// `mac-resource-watch.py` -- and all four publish and accept the SAME
    /// shape.  A missing key and an unknown key are the same failure:  the
    /// record is not the record this protocol publishes.
    static let ownerRecordKeys: Set<String> = ["pid", "host", "acquired_at", "lock", "start"]

    /// The longest start token this protocol accepts.
    ///
    /// This bound keeps a hostile file from putting an unbounded string in memory.
    static let ownerStartMax = 128
    static let ownerAcquiredAtFilesystemSkew: TimeInterval = 2
    static let ownerAcquiredAtFutureSkew: TimeInterval = 60

    /// True when a JSON number is really a boolean.
    ///
    /// `JSONSerialization` bridges JSON `true` and `false` to `NSNumber`, and
    /// an `NSNumber` holding 0 or 1 bridges back to `Bool` in Swift, so a
    /// pid cannot be told from a boolean by casting alone.  The CoreFoundation
    /// type is what tells them apart.
    static func isBooleanNumber(_ number: NSNumber) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(number as CFTypeRef) == CFBooleanGetTypeID()
        #else
        return false
        #endif
    }

    /// The host name this process runs on, in the exact form the other
    /// implementations compare against.
    ///
    /// `gethostname` rather than `ProcessInfo.processInfo.hostName`:  the
    /// Python side reads `socket.gethostname()`, which is this very call, so
    /// using it here makes the two byte-identical by construction rather than
    /// by luck.
    static func currentHostName() -> String {
        #if canImport(Darwin)
        var buffer = [CChar](repeating: 0, count: 256)
        guard gethostname(&buffer, buffer.count) == 0 else { return "" }
        return String(cString: buffer)
        #else
        return ProcessInfo.processInfo.hostName
        #endif
    }

    /// The C-locale start time of the process a pid names.
    ///
    /// A pid alone does not name a process:  the kernel hands the same number
    /// to somebody else once the original exits, and a reused pid that is
    /// ALIVE looks exactly like a holder that is still running.  The start
    /// time tells the two apart.
    ///
    /// Writers retain the local form during the reader-first rollout.
    /// Readers request UTC so changing the machine's zone cannot change their
    /// current-process token.  Neither mode inherits the caller's TZ.
    static func processStartToken(_ pid: Int32, utc: Bool = false) -> String {
        guard pid > 0 else { return "" }
        #if os(macOS)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-o", "lstart=", "-p", String(pid)]
        var environment: [String: String] = ["LC_ALL": "C"]
        if let path = getenv("PATH") {
            environment["PATH"] = String(cString: path)
        }
        if utc { environment["TZ"] = "UTC0" }
        task.environment = environment
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do {
            try task.run()
        } catch {
            return ""
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        guard task.terminationStatus == 0 else { return "" }
        guard let text = String(data: data, encoding: .utf8) else { return "" }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
        #else
        return ""
        #endif
    }

    /// Interpret a C-locale ps civil timestamp as UTC without changing locale.
    static func startTokenEpoch(_ token: String) -> TimeInterval? {
        let fields = token.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let weekdays = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                      "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard fields.count == 5,
              let weekday = weekdays.firstIndex(of: fields[0]),
              let month = months.firstIndex(of: fields[1]) else { return nil }
        let times = fields[3].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        let numeric = [fields[2], fields[4]] + times
        guard (1...2).contains(fields[2].count), fields[4].count == 4,
              times.count == 3, times.allSatisfy({ $0.count == 2 }),
              numeric.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy({ (48...57).contains($0) }) }),
              let day = Int(fields[2]), let year = Int(fields[4]),
              let hour = Int(times[0]), let minute = Int(times[1]), let second = Int(times[2]),
              (1...9999).contains(year), (1...31).contains(day),
              (0...23).contains(hour), (0...59).contains(minute), (0...59).contains(second)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let civil = DateComponents(year: year, month: month + 1, day: day,
                                   hour: hour, minute: minute, second: second)
        guard let date = calendar.date(from: civil) else { return nil }
        // Calendar normalizes impossible dates, so verify the components.
        let actual = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second, .weekday], from: date)
        guard actual.year == year, actual.month == month + 1, actual.day == day,
              actual.hour == hour, actual.minute == minute, actual.second == second,
              actual.weekday == weekday + 1 else { return nil }
        return date.timeIntervalSince1970
    }

    /// True when the owner record proves the holder is gone.
    ///
    /// A dead pid proves it at once.  A live pid does not, because the
    /// kernel hands the number to somebody else once the original exits:  the
    /// holder is gone when that pid now names a DIFFERENT process.
    /// UTC reads accept legacy local tokens within a bounded offset only
    /// when the process was already running at acquisition.
    /// An unreadable or unparseable token cannot speak for the lock, and
    /// the age rule decides.
    static func ownerIsGone(
        _ owner: OwnerRecord,
        lockModified: Date,
        ownerModified: Date
    ) -> Bool {
        if !isProcessAlive(owner.pid) { return true }
        let current = processStartToken(owner.pid, utc: true)
        if current.isEmpty { return false }
        guard let currentEpoch = startTokenEpoch(current),
              let recordedCivilEpoch = startTokenEpoch(owner.start) else { return false }
        // No timezone change can explain this gap, even if acquisition
        // metadata is unusable.  Match AFC's two readers.
        if abs(recordedCivilEpoch - currentEpoch) > 24 * 60 * 60 { return true }
        guard ownerAcquiredAtIsSane(
            owner.acquiredAt,
            lockModified: lockModified,
            ownerModified: ownerModified,
            now: Date()
        ) else { return false }
        // A legacy local token may differ only by its zone's UTC offset.
        // The acquisition bound prevents a newly reused pid from being
        // accepted as the prior holder merely because it started within a day,
        // including an exact legacy-local/new-UTC token collision.
        return currentEpoch > owner.acquiredAt
    }

    private static func ownerAcquiredAtIsSane(
        _ acquiredAt: Double,
        lockModified: Date,
        ownerModified: Date,
        now: Date
    ) -> Bool {
        guard acquiredAt.isFinite, ownerModified > lockModified else { return false }
        let lockEpoch = lockModified.timeIntervalSince1970
        let ownerEpoch = ownerModified.timeIntervalSince1970
        let nowEpoch = now.timeIntervalSince1970
        let skew = ownerAcquiredAtFilesystemSkew
        return lockEpoch - skew <= acquiredAt
            && acquiredAt <= ownerEpoch + skew
            && acquiredAt <= nowEpoch + ownerAcquiredAtFutureSkew
    }

    /// True when the recorded owner is definitely gone.
    ///
    /// A missing or unreadable owner file is *not* proof of anything: the
    /// shell holder never wrote one, so the caller falls back to the age
    /// rule.  Guessing wrong in that direction would steal a live lock.
    private var isOwnerGone: Bool {
        guard let times = ownerFileTimes(for: path), let owner = ownerRecord(),
              owner.pid > 0, owner.pid != getpid() else {
            return false
        }
        // A pid only means something on the machine that owns it, so a lock
        // held on another host cannot be taken over on the strength of a pid
        // that is not ours.
        guard owner.host == HousekeeperLock.currentHostName() else { return false }
        return HousekeeperLock.ownerIsGone(
            owner, lockModified: times.lockModified, ownerModified: times.ownerModified
        )
    }

    private func ownerRecordIsGone(_ owner: OwnerRecord, lockURL: URL) -> Bool {
        guard let times = ownerFileTimes(for: lockURL) else { return false }
        return HousekeeperLock.ownerIsGone(
            owner, lockModified: times.lockModified, ownerModified: times.ownerModified
        )
    }

    /// True when the owner file describes the holder of the lock that is
    /// there now.
    ///
    /// A holder that never wrote an owner file -- the shell holder -- leaves
    /// a leftover file from an earlier holder beside it.  That file names a
    /// pid that is gone, and reading it as the current holder would let a
    /// fresh live lock be taken over.  The owner file is only about the
    /// current holder when it is STRICTLY newer than the lock directory.
    ///
    /// Strictly, not "at least as new":  the other three implementations of
    /// this protocol refuse a record whose mtime equals the lock
    /// directory's, and two readers that disagree about the same file leave
    /// the fleet with conflicting ownership decisions about one lock.
    private func ownerFileTimes(for lockURL: URL) -> (lockModified: Date, ownerModified: Date)? {
        guard let ownerAttributes = try? fileManager.attributesOfItem(atPath: ownerPath.path),
              let ownerModified = ownerAttributes[.modificationDate] as? Date,
              let lockAttributes = try? fileManager.attributesOfItem(atPath: lockURL.path),
              let lockModified = lockAttributes[.modificationDate] as? Date else {
            return nil
        }
        guard ownerModified > lockModified else { return nil }
        return (lockModified, ownerModified)
    }

    /// The owner record, when the file holds one this protocol publishes.
    ///
    /// The types and the bounds of every value are checked, because the file
    /// is shared state that any process can write:  a record that is missing
    /// a key, carries an unknown key, or holds a value of the wrong type or
    /// out of bounds is not an owner record, and handing one to the
    /// lock-ownership logic would let a malformed file decide who holds the
    /// lock.
    private func ownerRecord() -> OwnerRecord? {
        guard let data = fileManager.contents(atPath: ownerPath.path),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return nil
        }
        guard Set(dict.keys) == HousekeeperLock.ownerRecordKeys else { return nil }
        // A float pid is refused the way the Python reader refuses a
        // non-int one; intValue would otherwise truncate 1234.5 to 1234.
        guard let pidNumber = dict["pid"] as? NSNumber,
              !HousekeeperLock.isBooleanNumber(pidNumber),
              !CFNumberIsFloatType(pidNumber as CFNumber) else {
            return nil
        }
        let pidValue = pidNumber.intValue
        guard pidValue > 0, pidValue <= Int(Int32.max) else { return nil }
        guard let host = dict["host"] as? String, !host.isEmpty else { return nil }
        guard let acquiredNumber = dict["acquired_at"] as? NSNumber,
              !HousekeeperLock.isBooleanNumber(acquiredNumber) else {
            return nil
        }
        let acquiredAt = acquiredNumber.doubleValue
        guard acquiredAt.isFinite else { return nil }
        guard let lock = dict["lock"] as? String, !lock.isEmpty else { return nil }
        guard let start = dict["start"] as? String,
              !start.isEmpty,
              // Unicode scalars, not grapheme clusters:  Python's len()
              // counts code points, and both readers must agree on the bound.
              start.unicodeScalars.count <= HousekeeperLock.ownerStartMax else {
            return nil
        }
        return OwnerRecord(pid: Int32(pidValue), host: host, acquiredAt: acquiredAt,
                           lock: lock, start: start)
    }

    /// The pid recorded in the owner file, when there is a readable one.
    private func ownerPid() -> Int32? {
        ownerRecord()?.pid
    }

    /// The pid the owner file names right now.
    private func currentOwnerPid() -> Int32? {
        ownerPid()
    }

    /// True when a pid still names a live process.
    ///
    /// Signal 0 delivers nothing; it only asks the kernel whether the process
    /// exists.  EPERM means it exists but belongs to somebody else, and that
    /// counts as alive.
    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    /// Record who holds the lock.
    ///
    /// The pid is what makes a killed holder recoverable.  The start time
    /// travels with the pid, because a pid the kernel has since handed to
    /// somebody else would otherwise look exactly like a live holder.
    ///
    /// A failure to write is not fatal: the lock directory is the real mutex,
    /// and the owner file only makes recovery fast.
    private func writeOwnerFile() {
        let start = HousekeeperLock.processStartToken(getpid())
        guard !start.isEmpty else {
            // Without the start time the record cannot tell the holder from
            // a reused pid, so none is written:  a missing owner file is an
            // ordinary state -- the shell holder writes none at all -- and
            // the age rule decides.
            return
        }
        let host = HousekeeperLock.currentHostName()
        guard !host.isEmpty else { return }
        let payload: [String: Any] = [
            "pid": Int(getpid()),
            "host": host,
            "acquired_at": Date().timeIntervalSince1970,
            "lock": path.path,
            "start": start,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return }
        // The record names a pid and a host and sits in a shared directory,
        // so it is PRIVATE to the user from creation, the same as the Python
        // writer's O_EXCL 0600 temp file:  a mode applied after the write
        // would leave a window, or a widened file if the chmod failed.  The
        // temp file is renamed over the record, so readers never see a
        // partial write.
        let tempPath = ownerPath.path + ".tmp.\(getpid())"
        let fd = open(tempPath, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { return }
        let written = data.withUnsafeBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return 0 }
            return Darwin.write(fd, base, buffer.count)
        }
        close(fd)
        guard written == data.count, rename(tempPath, ownerPath.path) == 0 else {
            unlink(tempPath)
            return
        }
    }

    /// Remove the owner file, but only when it is this process's own.
    ///
    /// A lock that was taken over while this one was still running names the
    /// new holder now, and deleting that file takes away the new holder's
    /// identity.
    ///
    /// A file that cannot be READ AS AN OWNER RECORD is left alone too.  A
    /// holder that cannot read the file cannot know whose it is, and
    /// deleting it would take away the identity of whoever really holds the
    /// lock now.  The same rule the AFC readers apply, and they are the
    /// other readers of this very file.
    private func removeOwnerFile() {
        guard let owner = ownerRecord() else { return }
        guard owner.pid == getpid() else { return }
        try? fileManager.removeItem(at: ownerPath)
    }

    /// Remove the owner file, but only when it names a given pid.
    ///
    /// This is the takeover's rule: the file belongs to the holder that was
    /// moved aside, and it goes only while it still names that holder.
    private func removeOwnerFile(naming pid: Int32) {
        guard currentOwnerPid() == pid else { return }
        try? fileManager.removeItem(at: ownerPath)
    }
}

// MARK: - Observing without taking

extension HousekeeperLock {
    /// What a reader sees at the lock path.
    enum ObservedState: String {
        case free
        case held
        case stale
        case unknown
    }

    /// The lock's state, read without taking, changing or removing anything.
    ///
    /// Free when nothing is at the path.  Stale when the directory is older than the stale
    /// window, or when its owner record names a holder that is gone.  Held otherwise.  A path
    /// that cannot be read, or is not a directory, is unknown.  The owner record's pid and
    /// host are used to decide and are never returned.
    func observedState() -> ObservedState {
        var info = stat()
        if lstat(path.path, &info) != 0 { return errno == ENOENT ? .free : .unknown }
        guard (info.st_mode & S_IFMT) == S_IFDIR,
              let attributes = try? fileManager.attributesOfItem(atPath: path.path),
              let modified = attributes[.modificationDate] as? Date else {
            return .unknown
        }
        if Date().timeIntervalSince(modified) > staleInterval { return .stale }
        if isOwnerGone { return .stale }
        return .held
    }
}
