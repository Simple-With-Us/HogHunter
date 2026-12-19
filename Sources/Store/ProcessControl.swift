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
        /// Part of the change was put back; the rest could not be.
        /// Only a restore produces this:  its steps are separate, and
        /// one landing while another is refused is reported as what
        /// it is — not rounded down to a failure or up to a success.
        case partial(String)
        case failed(String)

        var isAction: Bool {
            switch self {
            case .asked, .forced: return true
            case .changed, .blocked, .partial, .failed: return false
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
                case .partial(let why): reasons.append("\(result.name): \(why)")
                case .failed(let why): reasons.append("\(result.name): \(why)")
                case .asked, .forced: continue
                }
            }
            guard !reasons.isEmpty else { return nil }
            let listed = reasons.prefix(3).joined(separator: ", ")
            let extra = reasons.count > 3 ? ", and \(reasons.count - 3) more" : ""
            if actedOn == 0 {
                // A partial restore put part of a change back:  the
                // line must not claim nothing happened.
                let anyPartial = results.contains {
                    if case .partial = $0.outcome { return true }
                    return false
                }
                if anyPartial { return "Partly \(pastTense): \(listed)\(extra)." }
                return "Nothing was \(pastTense): \(listed)\(extra)."
            }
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

    /// One part of what Tame changes.  The two parts are restored
    /// separately, and macOS does not offer the two restores to the
    /// same callers, so they are never answered as one question.
    enum TameStep {
        case schedulingValue
        case backgroundClass
    }

    /// Whether Tame's restore of one step is available to a process
    /// running with the given privilege.
    ///
    /// It is stated with the privilege as an input, apart from the
    /// live process reads, so a test can put the same derivation on a
    /// double at the privilege the shipping app runs with — and the
    /// answer a double gives is then the answer production gives, not
    /// a copy of it.  The pattern is the Focus backend's `exactRestore`.
    static func restoreAvailability(step: TameStep, privileged: Bool) -> Bool {
        switch step {
        case .schedulingValue:
            // Putting the value back always means lowering it — Tame
            // only ever raises it — and donice, the function under
            // setpriority in Apple's published XNU source, refuses
            // exactly that to any caller that is not the superuser
            // (EACCES), the owner included.  The restore is available
            // only to a privileged process; the shipping app is not
            // one, so a value Tame sets stays set until the process
            // quits.  That is stated to the owner before Tame is
            // applied, recorded with the tame, and reported plainly
            // when a restore is refused — never discovered from a
            // raw system error after the fact.
            return privileged
        case .backgroundClass:
            // The class setter (do_background_proc in the same
            // source) checks ownership only, in both directions:
            // the app that moved its owner's process into the
            // background class may move it back out.  What no caller
            // can do is read the class the process held before —
            // the getter reads the caller's own state — so this
            // restore is gated on Tame's record of having set the
            // class, not on a read.
            return true
        }
    }

    /// Why a restore of the scheduling value was refused, in the
    /// owner's words.  The raw system error ("Operation not
    /// permitted") names the refusal without explaining it; this is
    /// the explanation every restore report uses instead.
    static let restoreUnavailableReason =
        "macOS will not let Hog Hunter raise its priority back — only a privileged process can do that, so it stays slowed until it quits"

    /// Whether the process is running tamed.
    ///
    /// The strong signal is read from the process itself:  a scheduling
    /// value of 15 or more, or the background scheduling class.  The
    /// gentler strengths are below that signal — Gentle asks for 10
    /// and changes no class, so a process it tamed reads exactly like
    /// one nobody touched, and its row offered Tame again instead of
    /// Restore Priority.  Those are answered from Tame's own record:
    /// a process this app tamed, still holding a lowered value, is
    /// tamed.  The record is the only widening there is — a process
    /// sitting at 10 that Tame never changed does not read as tamed,
    /// and is never offered a restore for a change this app did not
    /// make.
    static func isTamed(_ key: ProcessKey) -> Bool {
        guard key.pid > 1 else { return false }
        errno = 0
        let prio = getpriority(PRIO_PROCESS, id_t(key.pid))
        let value = errno == 0 ? Int(prio) : nil
        let background = getpriority(PRIO_DARWIN_PROCESS, id_t(key.pid)) == 1
        let recorded = TameRecord.contains(key)
        let tamed = isTamed(
            schedulingValue: value, backgroundClass: background, recordedByTame: recorded
        )
        if recorded, !tamed, value == 0 {
            // Tame's change is no longer there — the process was
            // restored outside this app — so the record is dropped
            // instead of going stale.
            TameRecord.forget([key])
        }
        return tamed
    }

    /// The tamed decision, with the readings passed in so a test can
    /// state them.
    static func isTamed(
        schedulingValue: Int?, backgroundClass: Bool, recordedByTame: Bool
    ) -> Bool {
        if let schedulingValue, schedulingValue >= 15 { return true }
        if backgroundClass { return true }
        guard recordedByTame, let schedulingValue else { return false }
        return schedulingValue > 0
    }

    /// The record of what Tame itself changed and has not put back.
    ///
    /// An entry is written when a tame lands — in full, or in part:
    /// a class change left behind by a failed value step is recorded
    /// too, once its compensation has been attempted, so the record
    /// never denies a change Tame made.  An entry is removed when
    /// its restore lands in full, and rewritten to what remains
    /// when a restore lands in part or is refused, so the record
    /// always states the true remaining state.  The record is kept
    /// across launches because a tame is.
    ///
    /// Records written by the identity-only record (a bare list of
    /// keys, from before the entries) are carried over on first
    /// read:  the Tame they came from was the strong one, so each
    /// key decodes as that tame — a value of 20 with the class set
    /// and no baseline recorded.
    enum TameRecord {
        /// One process Tame changed, and what remains of the change.
        struct Entry: Codable, Equatable {
            var key: ProcessKey
            /// The scheduling value the process held when Tame
            /// changed it, read just before the change.  Nil when it
            /// could not be read, and for carried-over records.
            var baselineValue: Int?
            /// The scheduling value this tame asked for, when that
            /// step landed.  Nil when the value step did not land.
            var appliedValue: Int?
            /// Whether this tame moved the process to the background
            /// scheduling class.  Restore Priority clears the class
            /// only for entries that say so:  the class a process
            /// held before Tame cannot be read back, so the record
            /// is the only proof of whose change it is.
            var appliedBackgroundClass: Bool
            /// Whether this app can put the scheduling value back,
            /// from `restoreAvailability` at the moment of the tame:
            /// the restore state travels with the record instead of
            /// being re-guessed when the restore is attempted.
            var valueRestoreAvailable: Bool
        }

        private static let defaultsKey = "ProcessControl.tamedProcessEntries"
        private static let legacyDefaultsKey = "ProcessControl.tamedProcesses"
        private static let lock = NSLock()
        private static let cap = 200

        /// Records entries, replacing any entry for the same
        /// process:  a later attempt's remaining state supersedes
        /// an earlier record of the same change.
        static func record(_ entries: [Entry], in defaults: UserDefaults = .standard) {
            guard !entries.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            var stored = load(from: defaults)
            for entry in entries {
                if let index = stored.firstIndex(where: { $0.key == entry.key }) {
                    stored[index] = entry
                } else {
                    stored.append(entry)
                }
            }
            save(Array(stored.suffix(cap)), to: defaults)
        }

        static func forget(_ keys: [ProcessKey], in defaults: UserDefaults = .standard) {
            guard !keys.isEmpty else { return }
            lock.lock()
            defer { lock.unlock() }
            let drop = Set(keys)
            save(load(from: defaults).filter { !drop.contains($0.key) }, to: defaults)
        }

        static func entry(for key: ProcessKey, in defaults: UserDefaults = .standard) -> Entry? {
            lock.lock()
            defer { lock.unlock() }
            return load(from: defaults).first { $0.key == key }
        }

        static func contains(_ key: ProcessKey, in defaults: UserDefaults = .standard) -> Bool {
            entry(for: key, in: defaults) != nil
        }

        private static func load(from defaults: UserDefaults) -> [Entry] {
            if let data = defaults.data(forKey: defaultsKey),
               let entries = try? JSONDecoder().decode([Entry].self, from: data) {
                return entries
            }
            // The identity-only record from before the entries.
            // Its tames were the strong behavior, so each key
            // carries over as that tame, with no baseline.
            if let data = defaults.data(forKey: legacyDefaultsKey),
               let keys = try? JSONDecoder().decode([ProcessKey].self, from: data) {
                let carried = keys.map {
                    Entry(
                        key: $0, baselineValue: nil, appliedValue: 20,
                        appliedBackgroundClass: true,
                        valueRestoreAvailable: restoreAvailability(
                            step: .schedulingValue, privileged: geteuid() == 0
                        )
                    )
                }
                save(carried, to: defaults)
                defaults.removeObject(forKey: legacyDefaultsKey)
                return carried
            }
            return []
        }

        private static func save(_ entries: [Entry], to defaults: UserDefaults) {
            guard let data = try? JSONEncoder().encode(entries) else { return }
            defaults.set(data, forKey: defaultsKey)
        }
    }


    /// Throttles every live member at the strength Tame has always used:
    /// the background scheduling class and nice level 20.
    @discardableResult
    static func tame(members: [ProcessKey], fallbackName: String) -> QuitOutcome {
        tame(members: members, fallbackName: fallbackName, strength: .strong)
    }

    /// Throttles every live member to the given strength.
    ///
    /// The value the process was found at is read before anything is
    /// written and recorded with the tame:  it is the value a
    /// restore aims for.  The steps land in order — the background
    /// class first at Strong, then the scheduling value — and a
    /// step that fails after an earlier one landed is compensated:
    /// the landed step is put back before the failure is reported,
    /// and whatever could not be put back is recorded, so a partial
    /// tame is never left invisible.  The gentler strengths ask for
    /// the scheduling value only and leave the process's scheduling
    /// class as it was found.
    @discardableResult
    static func tame(
        members: [ProcessKey], fallbackName: String, strength: TameStrength
    ) -> QuitOutcome {
        // What landed per member, by pid:  the baseline read before
        // the change, and the steps still in place when the action
        // finished, after any compensation.
        var landed: [pid_t: (baseline: Int?, value: Bool, backgroundClass: Bool)] = [:]
        let outcome = apply(to: members, fallbackName: fallbackName, pastTense: "tamed") { pid in
            let baseline = schedulingValue(of: pid)
            var classLanded = false
            if strength.usesBackgroundScheduling {
                errno = 0
                let darwinRes = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), PRIO_DARWIN_BG)
                let darwinErr = errno
                guard darwinRes == 0 else {
                    landed[pid] = (baseline, false, false)
                    return .failed(String(cString: strerror(darwinErr)))
                }
                classLanded = true
            }
            errno = 0
            let niceRes = setpriority(PRIO_PROCESS, id_t(pid), Int32(strength.requestedValue))
            let niceErr = errno
            guard niceRes == 0 else {
                // Compensate:  put the class back before reporting,
                // so the failure leaves the process as it was found.
                // If the compensation itself is refused, what remains
                // is recorded below — never silently left.
                var classRemains = false
                if classLanded {
                    errno = 0
                    classRemains = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0) != 0
                }
                landed[pid] = (baseline, false, classRemains)
                return .failed(String(cString: strerror(niceErr)))
            }
            landed[pid] = (baseline, true, classLanded)
            return .asked
        }
        // The record of what Tame itself changed is what lets the
        // gentler strengths read as tamed later — see isTamed — and
        // what the restore works from.  A partial landing that
        // survived compensation is recorded too.
        let valueRestoreAvailable = restoreAvailability(
            step: .schedulingValue, privileged: geteuid() == 0
        )
        var entries: [TameRecord.Entry] = []
        for result in outcome.results {
            guard let state = landed[result.key.pid] else { continue }
            guard result.outcome == .asked || state.backgroundClass else { continue }
            entries.append(TameRecord.Entry(
                key: result.key,
                baselineValue: state.baseline,
                appliedValue: state.value ? strength.requestedValue : nil,
                appliedBackgroundClass: state.backgroundClass,
                valueRestoreAvailable: valueRestoreAvailable
            ))
        }
        TameRecord.record(entries)
        return outcome
    }

    /// Puts back what Tame changed, per member, step by step.
    ///
    /// The value goes back to the one the process was found at (the
    /// record's baseline), or to 0 when no baseline was recorded.
    /// The background class is cleared only when the record says
    /// this app set it — a member with no record keeps the shipped
    /// behavior and is attempted, because the record cannot speak
    /// for it — and never for a tame that did not set it:  clearing
    /// a class this app did not set would change the process in a
    /// way Tame never made, and the class cannot be read back to
    /// check whose it is.
    ///
    /// A refused step is reported as what it is.  The value's
    /// refusal is the expected one for this app — the kernel will
    /// not let an unprivileged process lower a value back — and it
    /// is reported with `restoreUnavailableReason`, not the raw
    /// system error.  When one step lands and the other is refused
    /// the outcome is `.partial`, and the record is rewritten to
    /// what remains, so the state the record states is the state
    /// the process is in.
    @discardableResult
    static func untame(members: [ProcessKey], fallbackName: String) -> QuitOutcome {
        let byPid = Dictionary(
            members.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }
        )
        var restoredKeys: [ProcessKey] = []
        var remainingEntries: [TameRecord.Entry] = []
        let outcome = apply(to: members, fallbackName: fallbackName, pastTense: "restored") { pid in
            guard let key = byPid[pid] else {
                return .failed("the process could not be identified")
            }
            let entry = TameRecord.entry(for: key)
            let clearClass = entry?.appliedBackgroundClass ?? true
            var classLanded = false
            var classErr: Int32 = 0
            if clearClass {
                errno = 0
                classLanded = setpriority(PRIO_DARWIN_PROCESS, id_t(pid), 0) == 0
                classErr = errno
            }
            let target = entry?.baselineValue ?? 0
            errno = 0
            let valueLanded = setpriority(PRIO_PROCESS, id_t(pid), Int32(target)) == 0
            let valueErr = errno
            if valueLanded {
                if clearClass && !classLanded {
                    // The value is back; the class is not.  The
                    // record keeps the class as this app's remaining
                    // change.
                    remainingEntries.append(TameRecord.Entry(
                        key: key,
                        baselineValue: entry?.baselineValue,
                        appliedValue: nil,
                        appliedBackgroundClass: true,
                        valueRestoreAvailable: entry?.valueRestoreAvailable ?? true
                    ))
                    return .partial(
                        "its priority was put back, but its background scheduling could not be changed back (\(String(cString: strerror(classErr))))"
                    )
                }
                restoredKeys.append(key)
                return .asked
            }
            // The value step was refused or failed.  Record what
            // remains:  the value is still applied, and the class
            // remains only when this tame set it and the clear did
            // not land.
            let classRemains = (entry?.appliedBackgroundClass ?? false)
                && !(clearClass && classLanded)
            remainingEntries.append(TameRecord.Entry(
                key: key,
                baselineValue: entry?.baselineValue,
                appliedValue: entry?.appliedValue ?? schedulingValue(of: pid),
                appliedBackgroundClass: classRemains,
                valueRestoreAvailable: false
            ))
            let reason = (valueErr == EPERM || valueErr == EACCES)
                ? restoreUnavailableReason
                : String(cString: strerror(valueErr))
            if entry?.appliedBackgroundClass == true && clearClass && classLanded {
                return .partial("its background scheduling was put back, but \(reason)")
            }
            return .failed(reason)
        }
        TameRecord.forget(restoredKeys)
        TameRecord.record(remainingEntries)
        return outcome
    }

    /// The scheduling value a live process currently holds, or nil
    /// when it cannot be read.  Unlike the background class, the
    /// value read names the target itself.
    private static func schedulingValue(of pid: pid_t) -> Int? {
        errno = 0
        let value = getpriority(PRIO_PROCESS, id_t(pid))
        return errno == 0 ? Int(value) : nil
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
