import Darwin
import Foundation

/// The production seams behind Activity Focus:  where the engine's
/// injected questions meet this Mac.
///
/// This is the only place the Focus write path reaches a real process,
/// and it is deliberately narrow.  Every read and every write first
/// re-proves the identity — pid, start time and owner together — so a
/// recycled pid is never read as the process that was sampled, and never
/// written to.
///
/// Two limits of the system are answered honestly here rather than
/// worked around:
///
///  - The scheduling value (the ordinary priority value) can be read for
///    another process and put back exactly, by the same setpriority call
///    the shipped Tame path already uses to restore it.
///  - The Darwin background scheduling class cannot.  Apple's published
///    XNU source for the legacy getter reads the caller's own state
///    rather than the target's, so the class of another process cannot
///    be read back, and a change that cannot be read back cannot be
///    proved reversible.  The read therefore reports the class as
///    unreadable, and the reversibility gate refuses that step:  the
///    engine then writes only the scheduling value for that process and
///    says, in the outcome, that the background step was not made.  The
///    step is skipped per process, never guessed at.
enum ActivityFocusLiveBackend {
    /// A controller over the journal on disk, wired to this Mac.
    static func controller(
        journalStore: ActivityFocusJournalStore = ActivityFocusJournalStore()
    ) -> ActivityFocus.Controller {
        let loaded = journalStore.load()
        let seams = ActivityFocus.Seams(
            read: { read($0) },
            write: { write($0, $1, $2) },
            saveJournal: { journalStore.save($0) },
            reversibility: { reversibility($0, $1) },
            bootID: { ActivityFocusJournalStore.currentBootID }
        )
        return ActivityFocus.Controller(
            seams: seams, journal: loaded.journal, journalIsUnreadable: loaded.isUnreadable
        )
    }

    /// The wall clock and one-shot timers the session runs on.  A timer
    /// that fires late because the Mac slept fires once, which is what
    /// keeps a slept-through interval from arriving as a backlog.
    static func systemClock() -> ActivityFocusSession.Clock {
        ActivityFocusSession.Clock(
            now: { Date() },
            schedule: { delay, fire in
                let timer = Timer.scheduledTimer(
                    withTimeInterval: max(0.1, delay), repeats: false
                ) { _ in fire() }
                return { timer.invalidate() }
            }
        )
    }

    /// Whether the identity still names a live process, and which of the
    /// three readings that is:  matched, gone, or unanswerable.
    private enum IdentityCheck {
        case matched(uid: uid_t)
        case gone
        case unknown
    }

    private static func check(_ identity: ActivityFocus.Identity) -> IdentityCheck {
        guard let start = ProcessControl.startTime(identity.pid) else {
            // No start time:  the pid is either gone entirely or the read
            // itself failed, and the two are told apart by whether the
            // pid answers at all.
            if kill(identity.pid, 0) != 0, errno == ESRCH { return .gone }
            return .unknown
        }
        guard start == identity.startTime else { return .gone }
        guard let uid = ProcessControl.ownerUID(identity.pid) else { return .unknown }
        guard uid == identity.uid else { return .gone }
        return .matched(uid: uid)
    }

    /// Reads one identity's scheduling state.
    ///
    /// The background class is always reported unreadable for another
    /// process, for the XNU reason in this file's header:  a nil there
    /// is the truth, and the engine treats it as "this step cannot be
    /// made and put back", not as a failure of the whole read.
    static func read(_ identity: ActivityFocus.Identity) -> ActivityFocus.Reading {
        switch check(identity) {
        case .gone:
            return .gone
        case .unknown:
            return .unknown
        case .matched:
            errno = 0
            let value = getpriority(PRIO_PROCESS, id_t(identity.pid))
            let readError = errno
            return .state(ActivityFocus.State(
                nice: readError == 0 ? Int(value) : nil,
                darwinBackground: nil
            ))
        }
    }

    /// Writes one step of one identity, after re-proving the identity.
    static func write(
        _ identity: ActivityFocus.Identity, _ step: ActivityFocus.Step, _ value: Int
    ) -> ActivityFocus.WriteError? {
        guard case .matched = check(identity) else {
            return .failed("the process changed before the change could be made")
        }
        errno = 0
        let result: Int32
        switch step {
        case .nice:
            result = setpriority(PRIO_PROCESS, id_t(identity.pid), Int32(value))
        case .darwinBackground:
            result = setpriority(
                PRIO_DARWIN_PROCESS, id_t(identity.pid), value == 1 ? PRIO_DARWIN_BG : 0
            )
        }
        guard result != 0 else { return nil }
        let writeError = errno
        if writeError == EPERM || writeError == EACCES {
            return .notPermitted(String(cString: strerror(writeError)))
        }
        return .failed(String(cString: strerror(writeError)))
    }

    /// Whether one step of one identity could be put back exactly.
    ///
    /// The scheduling value can:  the process is the owner's own, its
    /// identity still matches, and the restore is the same call the
    /// shipped Restore Priority path makes.  The background class
    /// cannot, because its current state cannot be read for another
    /// process — see the header.
    static func reversibility(
        _ identity: ActivityFocus.Identity, _ step: ActivityFocus.Step
    ) -> ActivityFocus.Reversibility {
        switch check(identity) {
        case .gone:
            return .notReversible(reason: "the process is not the one that was sampled")
        case .unknown:
            return .notReversible(reason: "the process could not be read, so a change to it could not be proved reversible")
        case .matched(let uid):
            if let reason = ProcessControl.blockReason(
                pid: identity.pid, uid: uid, name: ProcessControl.liveName(identity.pid) ?? ""
            ) {
                return .notReversible(reason: reason)
            }
            return exactRestore(step: step, privileged: geteuid() == 0)
        }
    }

    /// Whether the exact restore of one step is available to a process
    /// running with the given privilege, for an identity the check
    /// above has already matched and the block rules have already
    /// cleared.
    ///
    /// It is stated with the privilege as an input, apart from the
    /// live process reads, so a test can put the same derivation on a
    /// double at the privilege the shipping app runs with — and the
    /// answer a double gives is then the answer production gives, not
    /// a copy of it.
    static func exactRestore(
        step: ActivityFocus.Step, privileged: Bool
    ) -> ActivityFocus.Reversibility {
        switch step {
        case .nice:
            return .reversible
        case .darwinBackground:
            return .notReversible(
                reason: "macOS cannot read another process's background scheduling class, so the change could not be put back exactly"
            )
        }
    }
}
