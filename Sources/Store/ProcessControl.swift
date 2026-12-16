import AppKit
import Darwin
import Foundation

/// Quitting or taming a process, deliberately.  Every member is re-checked
/// against the live process table at the moment of the action, so a pid that
/// was recycled between the last sample and the click is never signalled.
/// There is deliberately no entry point that takes a bare pid: the check needs
/// the start time the member was sampled with.
enum ProcessControl {
    /// Processes that keep the desktop alive.  Quitting any of these is a bad
    /// day, so the button is never offered for them.
    static let denylistedNames: Set<String> = [
        "kernel_task",
        "launchd",
        "WindowServer",
        "loginwindow",
        "Finder",
        "Dock",
        "SystemUIServer",
        "ControlCenter",
        "NotificationCenter",
        "coreaudiod",
        // The executable inside the bundle is still named HogHunter, so this
        // is what the process table reports.  "Hog Hunter" is listed too
        // because a sample can also pick up the bundle's display name.
        "HogHunter",
        "Hog Hunter",
    ]

    static let systemProcessReason = "system process"
    static let otherUserReason = "owned by another user"
    static let thisAppReason = "this app"

    /// Why Quit is unavailable for a sample, or nil when it is available.
    static func blockReason(for sample: ProcessSample) -> String? {
        blockReason(pid: sample.key.pid, uid: sample.uid, name: sample.name)
    }

    static func blockReason(pid: pid_t, uid: uid_t, name: String) -> String? {
        if pid == getpid() { return thisAppReason }
        if pid <= 1 { return systemProcessReason }
        if denylistedNames.contains(name) { return systemProcessReason }
        if uid != getuid() { return otherUserReason }
        return nil
    }

    enum Outcome: Equatable {
        /// A quit request was delivered.
        case asked
        /// The process was killed outright.
        case forced
        /// The pid no longer belongs to the process we sampled.
        case changed
        /// Blocked by ownership, the denylist, or being Hog Hunter itself.
        case blocked(String)
        case failed(String)

        var isAction: Bool {
            switch self {
            case .asked, .forced: return true
            case .changed, .blocked, .failed: return false
            }
        }
    }

    struct MemberResult {
        var key: ProcessKey
        var name: String
        var outcome: Outcome
    }

    struct QuitOutcome {
        var results: [MemberResult]
        /// What was done, for messages: "quit", "tamed", or "restored".
        var pastTense = "quit"

        var actedOn: Int { results.filter { $0.outcome.isAction }.count }

        /// A one-line explanation for the panel, or nil when everything worked.
        var message: String? {
            if results.isEmpty {
                return "That hog is only in history.\u{00A0} Switch to Now to act on a live process."
            }
            var reasons: [String] = []
            for result in results {
                switch result.outcome {
                case .changed: reasons.append("\(result.name) changed since sampling")
                case .blocked(let why): reasons.append("\(result.name) is \(why)")
                case .failed(let why): reasons.append("\(result.name): \(why)")
                case .asked, .forced: continue
                }
            }
            guard !reasons.isEmpty else { return nil }
            let listed = reasons.prefix(3).joined(separator: ", ")
            let extra = reasons.count > 3 ? ", and \(reasons.count - 3) more" : ""
            if actedOn == 0 { return "Nothing was \(pastTense): \(listed)\(extra)." }
            return "\(pastTense.capitalized) \(actedOn), skipped \(listed)\(extra)."
        }
    }

    /// Asks every live member of `row` to quit, or kills it when `force`.
    static func quit(_ row: HogRow, force: Bool) -> QuitOutcome {
        quit(members: row.keys, fallbackName: row.name, force: force)
    }

    /// Asks every live member to quit, or kills it when `force`.  A member
    /// whose pid now belongs to a different process is reported as changed
    /// and left alone.
    static func quit(members: [ProcessKey], fallbackName: String, force: Bool) -> QuitOutcome {
        apply(to: members, fallbackName: fallbackName, pastTense: "quit") { pid in
            send(to: pid, force: force)
        }
    }

    // MARK: - Process Priority & Taming

    /// How far Tame lowers a process, chosen in Settings.
    ///
    /// Strong is the behavior Tame has always had — the background
    /// scheduling class plus the lowest ordinary scheduling value — and
    /// it is the default, so an owner who never opens the setting tames
    /// exactly as before.  The strength is read when Tame is used, never
    /// watched:  changing the setting changes nothing that is already
    /// running, and takes effect on the next Tame.
    enum TameStrength: String, CaseIterable {
        case gentle
        case moderate
        case strong

        /// The scheduling value Tame requests for a process.
        var requestedValue: Int {
            switch self {
            case .gentle: return 10
            case .moderate, .strong: return 20
            }
        }

        /// Whether Tame also moves the process to the background
        /// scheduling class.
        var usesBackgroundScheduling: Bool { self == .strong }

        /// The plain-English lead:  what Tame does to this app, and
        /// which way its priority moves.
        var lead: String {
            switch self {
            case .gentle:
                return "Gentle Tame:  Lowers this app's CPU priority a little so other apps get CPU time first."
            case .moderate:
                return "Moderate Tame:  Lowers this app's CPU priority so other apps get CPU time first."
            case .strong:
                return "Strong Tame:  Lowers this app's CPU priority the most so other apps get CPU time first."
            }
        }

        /// The technical line under the lead, from the values the tame
        /// path actually requests.
        var technicalDetail: String {
            switch self {
            case .gentle:
                return "CPU scheduling adjustment: +10 (lower priority)."
            case .moderate:
                return "CPU scheduling adjustment: +20 (lower priority)."
            case .strong:
                return "CPU scheduling adjustment: +20 (lower priority) · macOS background scheduling."
            }
        }
    }

    /// Checks whether a process is running with background scheduling / nice priority.
    static func isTamed(pid: pid_t) -> Bool {
        guard pid > 1 else { return false }
        errno = 0
        let prio = getpriority(PRIO_PROCESS, id_t(pid))
        if errno == 0 && prio >= 15 { return true }
        let darwinBg = getpriority(PRIO_DARWIN_PROCESS, id_t(pid))
        return darwinBg == 1
    }

    /// Throttles every live member at the strength Tame has always used:
    /// the background scheduling class and nice level 20.
    @discardableResult
    static func tame(members: [ProcessKey], fallbackName: String) -> QuitOutcome {
        tame(members: members, fallbackName: fallbackName, strength: .strong)
    }

    /// Throttles every live member to the given strength.
    ///
    /// At Strong both calls must land: a nice change without the matching
    /// background scheduling class would report success for a half-tamed
    /// process.  The gentler strengths ask for the scheduling value only
    /// and leave the process's scheduling class as it was found.
    @discardableResult
    static func tame(
        members: [ProcessKey], fallbackName: String, strength: TameStrength
    ) -> QuitOutcome {
        apply(to: members, fallbackName: fallbackName, pastTense: "tamed") { pid in
            if strength.usesBackgroundScheduling {
                errno = 0
                let darwinRes = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG)
                let darwinErr = errno
                guard darwinRes == 0 else {
                    return .failed(String(cString: strerror(darwinErr)))
                }
            }
            errno = 0
            let niceRes = setpriority(PRIO_PROCESS, id_t(pid), Int32(strength.requestedValue))
            let niceErr = errno
            guard niceRes == 0 else { return .failed(String(cString: strerror(niceErr))) }
            return .asked
        }
    }

    /// Restores standard scheduling priority to every live member.
    @discardableResult
    static func untame(members: [ProcessKey], fallbackName: String) -> QuitOutcome {
        apply(to: members, fallbackName: fallbackName, pastTense: "restored") { pid in
            errno = 0
            let darwinRes = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0)
            let darwinErr = errno
            errno = 0
            let niceRes = setpriority(PRIO_PROCESS, id_t(pid), 0)
            let niceErr = errno
            guard darwinRes == 0 else { return .failed(String(cString: strerror(darwinErr))) }
            guard niceRes == 0 else { return .failed(String(cString: strerror(niceErr))) }
            return .asked
        }
    }

    /// The one place an action reaches a process.  Per member: the pid must
    /// still be the process that was sampled, then the block rules apply,
    /// then the action runs.
    private static func apply(
        to members: [ProcessKey],
        fallbackName: String,
        pastTense: String,
        _ action: (pid_t) -> Outcome
    ) -> QuitOutcome {
        var results: [MemberResult] = []
        for member in members {
            let name = currentName(member.pid) ?? fallbackName
            guard identityMatches(member) else {
                results.append(MemberResult(key: member, name: name, outcome: .changed))
                continue
            }
            let uid = currentUid(member.pid) ?? uid_t.max
            if let reason = blockReason(pid: member.pid, uid: uid, name: name) {
                results.append(MemberResult(key: member, name: name, outcome: .blocked(reason)))
                continue
            }
            results.append(MemberResult(key: member, name: name, outcome: action(member.pid)))
        }
        return QuitOutcome(results: results, pastTense: pastTense)
    }

    // MARK: - Sampling

    /// Which member of a row Sample for 3 Seconds may be pointed at.
    enum SampleChoice: Equatable {
        /// This process still is what the Mac sampled and may be sampled.
        case ready(ProcessKey, name: String)
        /// Every member's pid now belongs to something else, or has gone.
        case changed(name: String)
        /// A member was found but may not be sampled (this app, another user's).
        case blocked(name: String, reason: String)
    }

    /// The first member of `members` that is safe to sample.  Same live
    /// identity check as quit and tame: a recycled pid is never sampled.  The
    /// denylist is not applied, because sampling reads a process and does not
    /// stop it; ownership and Hog Hunter itself are.
    static func sampleChoice(members: [ProcessKey], fallbackName: String) -> SampleChoice {
        var firstBlock: (name: String, reason: String)?
        for member in members {
            let name = currentName(member.pid) ?? fallbackName
            guard identityMatches(member) else { continue }
            if let reason = sampleBlockReason(pid: member.pid, uid: currentUid(member.pid) ?? uid_t.max) {
                if firstBlock == nil { firstBlock = (name, reason) }
                continue
            }
            return .ready(member, name: name)
        }
        if let firstBlock { return .blocked(name: firstBlock.name, reason: firstBlock.reason) }
        return .changed(name: fallbackName)
    }

    static func sampleBlockReason(pid: pid_t, uid: uid_t) -> String? {
        if pid == getpid() { return thisAppReason }
        if pid <= 1 { return systemProcessReason }
        if uid != getuid() { return otherUserReason }
        return nil
    }

    // MARK: - Live re-checks

    /// True when the pid still belongs to the process the key describes.  A key
    /// with no start time cannot be verified, so it is treated as changed.
    static func identityMatches(_ member: ProcessKey) -> Bool {
        guard member.startTime != 0 else { return false }
        return startTime(member.pid) == member.startTime
    }

    static func startTime(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { pointer -> Int32 in
            pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { raw in
                proc_pid_rusage(pid, RUSAGE_INFO_V4, raw)
            }
        }
        return result == 0 ? info.ri_proc_start_abstime : nil
    }

    /// The owner of a live process, or nil when it cannot be read.  The
    /// same read `apply` re-checks before acting, shared with the Focus
    /// backend so both prove identity the same way.
    static func ownerUID(_ pid: pid_t) -> uid_t? { currentUid(pid) }

    /// The name the kernel reports for a live process, or nil when it
    /// cannot be read.
    static func liveName(_ pid: pid_t) -> String? { currentName(pid) }

    private static func currentUid(_ pid: pid_t) -> uid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return uid_t(info.pbi_uid)
    }

    private static func currentName(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let name = String(cString: buffer)
        return name.isEmpty ? nil : name
    }

    private static func send(to pid: pid_t, force: Bool) -> Outcome {
        if let app = NSRunningApplication(processIdentifier: pid) {
            let ok = force ? app.forceTerminate() : app.terminate()
            if ok { return force ? .forced : .asked }
        }
        if kill(pid, force ? SIGKILL : SIGTERM) == 0 {
            return force ? .forced : .asked
        }
        return .failed(String(cString: strerror(errno)))
    }
}
