import Darwin
import Foundation

/// Activity Focus: the reversible priority change behind "Prioritize this app".
///
/// Focus yields CPU priority from a bounded set of background competitors so
/// the app the owner picked gets more of the machine.  It never boosts the
/// target, never caps a process, never touches a system, root or other-user
/// process, and it never changes a foreground process.
///
/// The rules this file exists to hold:
///
///  - Nothing is written without a trustworthy baseline.  A process whose
///    original state could not be read for that exact identity is skipped
///    rather than changed, because a change that cannot be undone exactly is
///    not a change Focus may make.
///  - Nothing is written that cannot be undone.  A step whose change is
///    known to be irreversible is left alone before any write, and each
///    change records the state it found and the state it wrote.
///  - Each step stands on its own.  The nice value and the Darwin background
///    class are separate steps with separate baselines and separate
///    restores, so a step whose baseline cannot be trusted is left alone
///    while the other step still goes through.  A process that qualifies for
///    neither step is not changed at all.
///  - A manual change made after Focus applied is never overwritten.  The
///    restore judges each step on its own, and refuses a step whose live
///    value is neither the value Focus wrote nor the value it found.
///  - A pid that has been recycled is never restored.  An identity carries
///    the pid, the start time and the owner, and all three have to match.
///  - The intent is written down before the setter runs.  Every write records
///    the value it was found at and the value it is about to write, so a
///    crash in the window between the setter landing and the next save still
///    leaves a record that says what changed and what it was changed from.
///  - A journal that cannot be written stops the change it was meant to
///    record, because a change with no record cannot be put back.
///  - A change is made against the journal, not the other way round.  The
///    setter runs only after the record of what it is about to change has
///    reached the disk, and a journal that no longer holds that record stops
///    the setter rather than letting it run.
///  - An entry is never dropped because a read failed.  A read that could
///    not be answered is not proof that the process is gone, and dropping
///    the entry would lose the only record of a change that was never put
///    back.
///  - One entry per process.  A change made to a process this session
///    already changed keeps the value the process was found at the first
///    time, so a second change never raises the yield and never loses the
///    way back.
///  - A step that has been put back is retired, and the retirement is
///    written down.  A retired step is no longer Focus's work, so a change
///    back to the value Focus wrote is not mistaken for Focus's own work
///    and put back a second time.
///  - The reversibility gate is asked of each step on its own.  A step
///    that could not be put back is not written, and the other step still
///    goes through.
///  - Only the last write Focus confirmed is Focus's own work.  A live value
///    that is only an older write is a change somebody else made, so it is
///    left alone, and the one exception is a write that is still in flight:
///    its intent was written down before the setter ran, so it is put back.
///  - A retirement is written down as it happens.  Each step that is put
///    back is retired on the disk before the next step is put back, so a
///    restart cannot mistake a later manual change for Focus's work, and a
///    journal that could not be written is reported rather than swallowed.
///
/// The write path is not activated from this file.  Every write goes through
/// the injected `write` seam, so a test drives it with a double and nothing
/// here reaches a real priority change on its own.
enum ActivityFocus {
    /// The boot ID that means the boot could not be identified.
    ///
    /// It is not an identification.  The journal belongs to one boot, so a
    /// journal that cannot be tied to a verified boot is never restored and
    /// never extended.
    static let unknownBootID = "unknown"

    /// A process identity, with the start time and the owner beside the pid
    /// so a recycled pid is never mistaken for the process Focus changed.
    struct Identity: Hashable, Codable {
        let pid: pid_t
        let startTime: UInt64
        let uid: uid_t
    }

    /// One half of a priority change.
    ///
    /// The two are separate steps on purpose:  each carries its own baseline
    /// and its own restore, so one of them being untrustworthy does not stop
    /// the other.
    enum Step: String, Codable, CaseIterable {
        /// The ordinary nice value.
        case nice
        /// The Darwin background scheduling class.
        case darwinBackground
    }

    /// The scheduling state of a process, as read for one identity.
    ///
    /// A field that is nil could not be read.  A nil in the state Focus found
    /// means that half of the process could not be undone exactly, so Focus
    /// does not change it.
    struct State: Equatable, Codable {
        var nice: Int?
        var darwinBackground: Bool?

        /// True when the state carries everything the two steps need.
        var isComplete: Bool { nice != nil && darwinBackground != nil }
    }

    /// How much priority Focus yields from a competitor.
    enum Strength: String, CaseIterable, Equatable {
        /// A gentle yield:  the nice value moves a little.
        case mild
        /// A firm yield:  the nice value moves further and the process drops
        /// to the background scheduling class.
        case moderate

        /// The nice value a competitor is moved to, relative to the one it
        /// was found at.
        func niceValue(from current: Int) -> Int {
            switch self {
            case .mild: return current + 5
            case .moderate: return current + 10
            }
        }

        /// The steps this strength writes.
        var steps: [Step] {
            switch self {
            case .mild: return [.nice]
            case .moderate: return [.nice, .darwinBackground]
            }
        }
    }

    /// Why a write did not land.
    ///
    /// The two cases are kept apart on purpose:  a write that was refused
    /// because the process may not be changed is a permission problem, and
    /// the same permission would be needed to put the change back.  That is
    /// not the same as a write that failed for any other reason.
    enum WriteError: Equatable {
        /// The write was refused because the process may not be changed.
        case notPermitted(String)
        /// The write failed for some other reason.
        case failed(String)
    }

    /// Whether a change to one step could be put back exactly.
    ///
    /// This is a different question from the read.  The read says what the
    /// state is;  this says whether this step is allowed to be changed at
    /// all.  A change that is known to be irreversible is never made, so the
    /// step is left exactly as it was found.
    enum Reversibility: Equatable {
        /// The change can be put back exactly.
        case reversible
        /// The change cannot be put back exactly, and it is known before any
        /// write:  the write must not happen at all.
        case notReversible(reason: String)
    }

    /// One write Focus made to one step.
    ///
    /// The attempt is written down before the setter runs.  That is what
    /// makes the crash window between the setter landing and the next save
    /// survivable:  the attempt already says what the value was changed
    /// from and what it was changed to, so the step can be put back even
    /// though nothing was saved after it landed.
    struct Attempt: Equatable, Codable {
        /// The value the process held before this write.
        let from: Int
        /// The value this write put there.
        let to: Int
        /// True when the write was seen to land.
        var landed: Bool
    }

    /// One step of a change, with the value it was found at and every write
    /// Focus made to it.
    struct StepRecord: Equatable, Codable {
        /// Which half of the priority this record is about.
        let step: Step
        /// The value the process held before Focus ever touched this step.
        ///
        /// It is the value before the first change, not the value before the
        /// most recent one, so a second change to the same step does not
        /// lose the way back to the value the process was found at.
        let original: Int
        /// Every write Focus made for this step, oldest first.
        ///
        /// A write is written down before the setter runs, so the list can
        /// hold a value that never landed.  A live value that is one of the
        /// values in this list is Focus's own work;  a live value that is
        /// not is a change somebody else made.
        var attempts: [Attempt]
        /// True when the step was put back and is no longer Focus's work.
        var retired: Bool
        /// True when a put-back of this step is in flight.
        ///
        /// The intent is written down before the setter runs, so a restart
        /// can tell a setter that never ran from one that ran and was never
        /// written down.  A step in flight whose live value cannot be told
        /// apart from a change somebody else made is left alone.
        var restoring: Bool

        enum CodingKeys: String, CodingKey {
            case step, original, attempts, retired, restoring
            case intended, landed
        }

        init(
            step: Step,
            original: Int,
            attempts: [Attempt],
            retired: Bool = false,
            restoring: Bool = false
        ) {
            self.step = step
            self.original = original
            self.attempts = attempts
            self.retired = retired
            self.restoring = restoring
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            step = try container.decode(Step.self, forKey: .step)
            original = try container.decode(Int.self, forKey: .original)
            retired = try container.decodeIfPresent(Bool.self, forKey: .retired) ?? false
            restoring = try container.decodeIfPresent(Bool.self, forKey: .restoring) ?? false
            if let attempts = try container.decodeIfPresent([Attempt].self, forKey: .attempts) {
                self.attempts = attempts
            } else if let intended = try container.decodeIfPresent(Int.self, forKey: .intended) {
                // A record written before the attempt list existed:  one
                // write, from the value the step was found at to the value
                // it was written to.
                let landed = try container.decodeIfPresent(Bool.self, forKey: .landed) ?? true
                self.attempts = [Attempt(from: original, to: intended, landed: landed)]
            } else {
                self.attempts = []
            }
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(step, forKey: .step)
            try container.encode(original, forKey: .original)
            try container.encode(attempts, forKey: .attempts)
            try container.encode(retired, forKey: .retired)
            try container.encode(restoring, forKey: .restoring)
        }

        /// The values on this step that are Focus's own work right now.
        ///
        /// The last write Focus confirmed is the one it owns, so a live
        /// value that is only an older write is a change somebody else made
        /// and it is left alone.
        ///
        /// The one exception is a write that is still in flight:  the intent
        /// was written down before the setter ran, so if the crash came
        /// between the two, that value is Focus's own write and it has to
        /// be put back.
        var ownedValues: [Int] {
            var values: [Int] = []
            if let confirmed = attempts.last(where: { $0.landed }) {
                values.append(confirmed.to)
            }
            if let pending = attempts.last, !pending.landed {
                values.append(pending.to)
            }
            return values
        }
    }

    /// One change Focus made, recorded so it can be undone.
    struct Change: Equatable, Codable {
        /// Who was changed.
        var identity: Identity
        /// The name the change was made under, for the report.
        var name: String
        /// The state the process was found in.
        ///
        /// It is the state before Focus ever touched this process.  A second
        /// change to the same process does not replace it.
        var baseline: State
        /// The state Focus wrote.  A step that did not land is absent here.
        var applied: State
        /// The steps that landed, in the order they landed.
        var landed: [Step]
        /// The per-step record of what each step was found at and what it
        /// was written to.  It is empty in a journal written before the
        /// per-step record existed, and the records are rebuilt from the
        /// baseline and the applied state in that case.
        var steps: [StepRecord]

        enum CodingKeys: String, CodingKey {
            case identity, name, baseline, applied, landed, steps
        }

        init(
            identity: Identity,
            name: String,
            baseline: State,
            applied: State,
            landed: [Step],
            steps: [StepRecord] = []
        ) {
            self.identity = identity
            self.name = name
            self.baseline = baseline
            self.applied = applied
            self.landed = landed
            self.steps = steps
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            identity = try container.decode(Identity.self, forKey: .identity)
            name = try container.decode(String.self, forKey: .name)
            baseline = try container.decode(State.self, forKey: .baseline)
            applied = try container.decode(State.self, forKey: .applied)
            landed = try container.decode([Step].self, forKey: .landed)
            steps = try container.decodeIfPresent([StepRecord].self, forKey: .steps) ?? []
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(identity, forKey: .identity)
            try container.encode(name, forKey: .name)
            try container.encode(baseline, forKey: .baseline)
            try container.encode(applied, forKey: .applied)
            try container.encode(landed, forKey: .landed)
            try container.encode(steps, forKey: .steps)
        }

        /// The per-step records of this change that are still Focus's work.
        ///
        /// A step that was put back is retired, and it is not in this list:
        /// it is no longer Focus's work, so a change back to the value Focus
        /// wrote is not mistaken for Focus's own work and put back a second
        /// time.
        ///
        /// A journal written before the per-step record existed carries none,
        /// so the records are rebuilt from the baseline and the applied
        /// state:  for a step that landed, the baseline holds what it was
        /// found at and the applied state holds what Focus wrote.
        var pendingSteps: [StepRecord] {
            if !steps.isEmpty { return steps.filter { !$0.retired } }
            return landed.compactMap { step in
                guard let original = ActivityFocus.value(of: step, in: baseline),
                      let intended = ActivityFocus.value(of: step, in: applied)
                else { return nil }
                return StepRecord(
                    step: step,
                    original: original,
                    attempts: [Attempt(from: original, to: intended, landed: true)]
                )
            }
        }
    }

    /// The value a state holds for one step.
    ///
    /// The background class is held as a number so that it can be compared
    /// with the value a step writes.
    static func value(of step: Step, in state: State) -> Int? {
        switch step {
        case .nice: return state.nice
        case .darwinBackground: return state.darwinBackground.map { $0 ? 1 : 0 }
        }
    }

    /// The name of a step, for the report.
    static func name(of step: Step) -> String {
        switch step {
        case .nice: return "the nice value"
        case .darwinBackground: return "the background class"
        }
    }

    /// One process Focus may consider changing.
    struct Candidate: Equatable {
        let identity: Identity
        let name: String
        /// True when the process is the foreground one, is protected, or
        /// belongs to another user.  An excluded candidate is never changed.
        var isExcluded: Bool
        /// Why it is excluded, for the report.
        var exclusionReason: String?
    }

    /// What happened to one candidate.
    enum Outcome: Equatable {
        /// The process was changed and can be undone.
        ///
        /// The note is not empty when something about the change needs
        /// saying:  a step that was left alone because it could not be put
        /// back, or a journal that could not be updated after the change.
        case applied(Change, note: String?)
        /// The process was put back the way it was found.
        case restored(String)
        /// The process was not changed, with the reason.
        case skipped(String)
        /// The change was attempted and could not be completed.
        case failed(String)
        /// The process was not changed because the change could not be put
        /// back.  Nothing was written at all.
        case notReversible(String)
    }

    /// The record of what this session changed and has not undone.
    ///
    /// The journal belongs to one boot.  A journal from another boot is never
    /// restored:  the pids in it mean nothing after a restart, and the start
    /// times they carry cannot be matched against a new process table.
    struct Journal: Codable, Equatable {
        /// The boot this journal belongs to.
        var bootID: String
        /// The changes this session made and has not undone.
        var entries: [Change]
    }

    /// What a read of one identity found.
    enum Reading: Equatable {
        /// The state was read.
        case state(State)
        /// The identity is not in the process table any more:  the process
        /// is gone, or the pid was recycled.
        case gone
        /// The state could not be read.
        ///
        /// This is not the same as being gone.  Nothing is known about the
        /// process, so a change that was never put back must not be
        /// forgotten and a change must not be made.
        case unknown
    }

    /// Everything the controller reaches the system through.
    ///
    /// Every seam is injected, so a test drives the whole controller with
    /// doubles and no test reaches a real process.
    struct Seams {
        /// Reads the live state of one identity.
        ///
        /// It says when the identity no longer matches the process table,
        /// which covers both a process that is gone and a pid that was
        /// recycled, and it says when the read could not be answered, which
        /// is not the same thing.
        var read: (Identity) -> Reading
        /// Writes one step.  It returns nil when the write landed and the
        /// error when it did not.
        var write: (Identity, Step, Int) -> WriteError?
        /// Saves the journal.  It returns nil when the journal reached the
        /// disk and the reason when it did not.
        ///
        /// It is called before a write and after a restore, so the record on
        /// disk is never behind the change.  A journal that could not be
        /// saved stops the change it was meant to record.
        var saveJournal: (Journal) -> String?
        /// Whether a change to one step of this identity could be put back
        /// exactly.
        ///
        /// It is asked of every step on its own, before anything is
        /// written, and it is a different question from the read.
        var reversibility: (Identity, Step) -> Reversibility
        /// The boot this machine is in.
        var bootID: () -> String
    }

    /// Applies and undoes a Focus change.
    ///
    /// It is a reference type on purpose:  the journal lives in it, so a step
    /// that lands is recorded before the step after it looks at the journal.
    /// The save seam persists it.
    final class Controller {
        var seams: Seams
        /// The journal, held here so that a step records what it did before
        /// the next step reads it.  The save seam persists it.
        var journal: Journal
        /// True when the journal on disk could not be read.  It may name
        /// changes that were never put back, so nothing is changed and
        /// nothing is erased while it is true.
        var journalIsUnreadable: Bool

        init(seams: Seams, journal: Journal, journalIsUnreadable: Bool = false) {
            self.seams = seams
            self.journal = journal
            self.journalIsUnreadable = journalIsUnreadable
        }

        /// The boot this machine is in, when it could be identified.
        ///
        /// A boot ID of "unknown" is not an identification:  the journal
        /// belongs to one boot, and without a verified boot there is no way
        /// to tell whether the entries on disk are from this boot or from a
        /// previous one.
        var verifiedBootID: String? {
            let boot = seams.bootID()
            guard !boot.isEmpty, boot != ActivityFocus.unknownBootID else { return nil }
            return boot
        }

        /// The journal as the write path sees it:  the entries of this
        /// boot, without the ones whose process is really gone.
        ///
        /// An entry from another boot is dropped rather than restored.
        ///
        /// An entry is never dropped because a read could not be answered.
        /// An unknown read is not proof that the process is gone, and
        /// dropping the entry would lose the only record of a change that
        /// was never put back.  Only a read that says the identity is gone
        /// drops the entry, and then there is nothing left to put back.
        private func liveJournal() -> Journal {
            guard let boot = verifiedBootID else {
                return Journal(bootID: seams.bootID(), entries: [])
            }
            guard journal.bootID == boot else {
                return Journal(bootID: boot, entries: [])
            }
            let kept = journal.entries.filter { entry in
                if case .gone = seams.read(entry.identity) { return false }
                return true
            }
            return Journal(bootID: boot, entries: kept)
        }

        /// The journal as the restore and the recovery see it:  every entry
        /// of this boot, including one whose process is gone or recycled.
        ///
        /// They have to see such an entry so they can report that there is
        /// nothing to put back, rather than dropping it in silence.
        private func bootJournal() -> Journal {
            guard let boot = verifiedBootID else {
                return Journal(bootID: seams.bootID(), entries: [])
            }
            guard journal.bootID == boot else {
                return Journal(bootID: boot, entries: [])
            }
            return Journal(bootID: boot, entries: journal.entries)
        }

        /// Puts the journal in memory and on disk in one step.
        ///
        /// The in-memory copy is what the next step reads, so a step that
        /// lands is recorded before the step after it looks at the journal.
        /// It returns nil when the journal reached the disk and the reason
        /// when it did not.
        ///
        /// The in-memory copy is updated either way, because a change that
        /// landed is a fact even when the record of it could not be written.
        @discardableResult
        private func commit(_ journal: Journal) -> String? {
            self.journal = journal
            return seams.saveJournal(journal)
        }

        /// Why nothing may be changed right now, when there is a reason.
        ///
        /// An unreadable journal may name changes that were never put back,
        /// and a boot that could not be identified cannot be told apart from
        /// a previous one.  Neither may be extended with a new change.
        private func applyRefusal() -> String? {
            if journalIsUnreadable {
                return "the journal could not be read, so nothing was changed"
            }
            if verifiedBootID == nil {
                return "this boot could not be identified, so nothing was changed"
            }
            return nil
        }

        /// Applies Focus to the competitors of one target.
        ///
        /// A candidate that is excluded is skipped and named.  A candidate
        /// whose baseline cannot be read is skipped too, because Focus does
        /// not make a change it cannot undo exactly.  A candidate that
        /// qualifies for no step at all is skipped with that reason.
        func apply(target: Identity, strength: Strength, candidates: [Candidate]) -> [Outcome] {
            if let refusal = applyRefusal() {
                return candidates.map { _ in .skipped(refusal) }
            }
            var outcomes: [Outcome] = []
            for candidate in candidates {
                outcomes.append(applyOne(target: target, strength: strength, candidate: candidate))
            }
            return outcomes
        }

        /// Puts back what this session changed.
        ///
        /// A restore that cannot put a process back leaves its entry in the
        /// journal, so the next attempt still knows about it, and reports
        /// the failure rather than claiming the process was restored.
        ///
        /// Every entry of this boot is reported, including one whose process
        /// is gone or recycled:  that entry is skipped and dropped, because
        /// there is nothing left to put back, but it is still said out loud.
        func restoreAll() -> [Outcome] {
            if let refusal = restoreRefusal() {
                return refusal
            }
            var outcomes: [Outcome] = []
            var journal = bootJournal()
            var keep: Set<ActivityFocus.Identity> = []
            for entry in journal.entries {
                let result = reconcile(entry) { step, intent in
                    switch intent {
                    case .begin:
                        return self.markRestoring(step, of: entry.identity, in: &journal)
                    case .complete:
                        return self.retire(step, of: entry.identity, in: &journal)
                    case .cancel:
                        return self.cancelRestoring(step, of: entry.identity, in: &journal)
                    }
                }
                switch result.outcome {
                case .gone:
                    outcomes.append(.skipped("\(entry.name) is gone, so there is nothing to put back"))
                case .nothingToDo:
                    outcomes.append(.skipped("\(entry.name) has nothing left to put back"))
                case .restored:
                    outcomes.append(.restored("\(entry.name) was put back the way it was found"))
                case .refused(let reason):
                    outcomes.append(.failed(reason))
                    keep.insert(entry.identity)
                case .failed(let reason):
                    outcomes.append(.failed(reason))
                    keep.insert(entry.identity)
                case .unknown(let reason):
                    outcomes.append(.failed(reason))
                    keep.insert(entry.identity)
                }
            }
            // The entries that are kept are the ones the journal holds now,
            // so a step that was marked as being put back is not lost when
            // the journal is written at the end.
            journal.entries = journal.entries.filter { keep.contains($0.identity) }
            if let reason = commit(journal) {
                // The journal could not be written, so the record of what
                // was put back is not on the disk, and a restart could
                // mistake a later manual change for Focus's work.
                outcomes.append(
                    .failed(
                        "the journal could not be written, so the record of what was put back is not on the disk: "
                            + reason
                    )
                )
            }
            return outcomes
        }

        /// Reconciles the journal against the live state after a crash.
        ///
        /// A change whose process no longer matches its identity is dropped,
        /// because there is nothing left to put back.  A change whose live
        /// state still holds what Focus wrote is restored.  A change whose
        /// live state no longer matches is left alone and reported, because a
        /// manual change after the fact is not Focus's to overwrite.
        func recover() -> [Outcome] {
            if let refusal = restoreRefusal() {
                return refusal
            }
            var outcomes: [Outcome] = []
            var journal = bootJournal()
            var keep: Set<ActivityFocus.Identity> = []
            for entry in journal.entries {
                let result = reconcile(entry) { step, intent in
                    switch intent {
                    case .begin:
                        return self.markRestoring(step, of: entry.identity, in: &journal)
                    case .complete:
                        return self.retire(step, of: entry.identity, in: &journal)
                    case .cancel:
                        return self.cancelRestoring(step, of: entry.identity, in: &journal)
                    }
                }
                switch result.outcome {
                case .gone:
                    outcomes.append(.skipped("\(entry.name) is gone, so there is nothing to put back"))
                case .nothingToDo:
                    outcomes.append(.skipped("\(entry.name) has nothing left to put back"))
                case .restored:
                    outcomes.append(.restored("\(entry.name) was put back the way it was found"))
                case .refused(let reason):
                    outcomes.append(.skipped(reason))
                    keep.insert(entry.identity)
                case .failed(let reason):
                    outcomes.append(.failed(reason))
                    keep.insert(entry.identity)
                case .unknown(let reason):
                    outcomes.append(.skipped(reason))
                    keep.insert(entry.identity)
                }
            }
            // The entries that are kept are the ones the journal holds now,
            // so a step that was marked as being put back is not lost when
            // the journal is written at the end.
            journal.entries = journal.entries.filter { keep.contains($0.identity) }
            if let reason = commit(journal) {
                outcomes.append(
                    .failed(
                        "the journal could not be written, so the record of what was put back is not on the disk: "
                            + reason
                    )
                )
            }
            return outcomes
        }

        /// Why nothing may be put back right now, when there is a reason.
        ///
        /// The journal on disk is left exactly as it is in both cases:  an
        /// unreadable journal may be the only record of a change that was
        /// never put back, and a journal that cannot be tied to this boot
        /// cannot be told apart from one that can.
        private func restoreRefusal() -> [Outcome]? {
            if journalIsUnreadable {
                return [.skipped("the journal could not be read, so nothing was put back")]
            }
            if verifiedBootID == nil {
                guard !journal.entries.isEmpty else { return nil }
                return [.skipped("this boot could not be identified, so nothing was put back")]
            }
            return nil
        }

        // MARK: - One candidate

        private func applyOne(
            target: Identity,
            strength: Strength,
            candidate: Candidate
        ) -> Outcome {
            if candidate.isExcluded {
                return .skipped(candidate.exclusionReason ?? "excluded")
            }
            if candidate.identity == target {
                return .skipped("the target is never changed")
            }

            // The reversibility gate is asked of each step on its own.  It
            // is a different question from the read:  the read says what
            // the state is, and the gate says whether this step could ever
            // be put back.  A step that could not be put back is not
            // written, and the other step still goes through.
            var allowed: [Step] = []
            var refusals: [String] = []
            for step in strength.steps {
                switch seams.reversibility(candidate.identity, step) {
                case .reversible:
                    allowed.append(step)
                case .notReversible(let reason):
                    refusals.append(
                        "\(ActivityFocus.name(of: step)) could not be put back: \(reason)"
                    )
                }
            }
            guard !allowed.isEmpty else {
                return .notReversible(
                    "\(candidate.name) was not changed because it could not be put back: "
                        + refusals.joined(separator: " ")
                )
            }

            // The state the process is in right now.  A process that cannot
            // be read is not changed:  a change that cannot be undone
            // exactly is not a change Focus may make.
            let current: State
            switch seams.read(candidate.identity) {
            case .state(let state):
                current = state
            case .gone:
                return .skipped("\(candidate.name) no longer matches the process it was sampled as")
            case .unknown:
                return .skipped("\(candidate.name) could not be read, so it was not changed")
            }

            // Each step is judged on its own baseline:  a process whose
            // background class cannot be read can still have its nice value
            // yielded, and the other way round.
            var writable: [Step] = []
            for step in allowed {
                switch step {
                case .nice:
                    guard current.nice != nil else { continue }
                case .darwinBackground:
                    guard current.darwinBackground != nil else { continue }
                }
                writable.append(step)
            }
            guard !writable.isEmpty else {
                return .skipped("\(candidate.name) could not be read well enough to change it and put it back")
            }

            // The journal holds one entry per process.  A process this
            // session has already changed keeps the value it was found at
            // the first time, so a second change never replaces that
            // baseline and never loses the way back.
            var journal = liveJournal()
            let before = journal
            var entry: Change
            if let index = journal.entries.firstIndex(where: { $0.identity == candidate.identity }) {
                entry = journal.entries[index]
            } else {
                entry = Change(
                    identity: candidate.identity,
                    name: candidate.name,
                    baseline: current,
                    applied: current,
                    landed: [],
                    steps: []
                )
                journal.entries.append(entry)
            }
            if let reason = commit(journal) {
                // The record of this change could not be written, so the
                // change must not be made:  a change with no record cannot
                // be put back.
                self.journal = before
                return .failed(
                    "\(candidate.name) was not changed because the journal could not be saved: \(reason)"
                )
            }

            var applied = entry.applied
            var landed = entry.landed
            var records = entry.steps
            var notes = refusals
            var wrote = false

            for step in writable {
                guard let liveValue = ActivityFocus.value(of: step, in: current) else { continue }

                // A retired record is not this session's work any more, so a
                // new change to that step starts a fresh record of it.
                records.removeAll { $0.step == step && $0.retired }
                let owned = records.first { $0.step == step }
                let original = owned?.original ?? liveValue

                if let owned,
                   liveValue != original,
                   !owned.ownedValues.contains(liveValue) {
                    // Somebody else changed the value since Focus applied, so
                    // it is not Focus's to change again.
                    notes.append(
                        "\(candidate.name) was changed by something else since Focus applied, so "
                            + "\(ActivityFocus.name(of: step)) was left alone"
                    )
                    continue
                }

                // The value to write is measured from the value the step was
                // found at the first time, so a second change never raises
                // the yield and never loses the way back.
                let value: Int
                switch step {
                case .nice:
                    value = strength.niceValue(from: original)
                case .darwinBackground:
                    value = 1
                }
                if value == liveValue {
                    // The step already holds the value this change asks
                    // for, so there is nothing to write and nothing to put
                    // back.
                    continue
                }

                // The intent is written down before the setter runs:  the
                // value it was found at and the value about to be written.
                // A crash between the two leaves a record that says exactly
                // what was changed and what it was changed from.
                let attempt = Attempt(from: liveValue, to: value, landed: false)
                if let index = records.firstIndex(where: { $0.step == step }) {
                    records[index].attempts.append(attempt)
                    // A fresh write of this step supersedes a put-back of
                    // it that was still in flight.  The new write is what
                    // the record is about now, so the older intent must
                    // not keep the step from being put back:  a restore
                    // that found the flag would refuse to put the value
                    // back, and the process would stay at the priority
                    // Focus gave it for good.
                    records[index].restoring = false
                } else {
                    records.append(
                        StepRecord(step: step, original: original, attempts: [attempt])
                    )
                }
                if let failure = recordChange(
                    candidate.identity,
                    applied: applied,
                    landed: landed,
                    steps: records
                ) {
                    // The record of this step could not be written, so the
                    // setter must not run:  a change with no record of what
                    // it changed cannot be put back.
                    let partial = Change(
                        identity: candidate.identity,
                        name: candidate.name,
                        baseline: entry.baseline,
                        applied: applied,
                        landed: landed,
                        steps: records
                    )
                    let result = reconcile(partial) { _, _ in nil }
                    switch result.outcome {
                    case .gone, .restored, .nothingToDo:
                        removeEntry(for: candidate.identity)
                        return .failed(
                            "\(candidate.name) was not changed because the journal could not be saved: \(failure.reason)"
                        )
                    case .refused(let why):
                        return .failed(
                            "\(candidate.name) was partly changed and the journal could not be saved, so the entry was kept: \(failure.reason).\u{00A0} \(why)"
                        )
                    case .failed(let why):
                        return .failed(
                            "\(candidate.name) was partly changed and the journal could not be saved, so the entry was kept.\u{00A0} \(why)"
                        )
                    case .unknown(let why):
                        return .failed(
                            "\(candidate.name) was partly changed and the journal could not be saved, so the entry was kept.\u{00A0} \(why)"
                        )
                    }
                }

                if let error = seams.write(candidate.identity, step, value) {
                    // A step that failed does not leave the process half
                    // changed:  the steps that did land are put back before
                    // the change is reported.
                    let partial = Change(
                        identity: candidate.identity,
                        name: candidate.name,
                        baseline: entry.baseline,
                        applied: applied,
                        landed: landed,
                        steps: records
                    )
                    let message: String
                    switch error {
                    case .notPermitted(let why):
                        message = "\(candidate.name) could not be changed: \(why)"
                    case .failed(let why):
                        message = "\(candidate.name): \(why)"
                    }
                    let result = reconcile(partial) { _, _ in nil }
                    switch result.outcome {
                    case .gone, .restored, .nothingToDo:
                        removeEntry(for: candidate.identity)
                    case .refused, .failed, .unknown:
                        keepEntry(retire(result.retired, in: entry), in: &journal)
                    }
                    return .failed(message)
                }

                // The step landed.
                wrote = true
                switch step {
                case .nice: applied.nice = value
                case .darwinBackground: applied.darwinBackground = value == 1
                }
                if !landed.contains(step) {
                    landed.append(step)
                }
                if let index = records.firstIndex(where: { $0.step == step }) {
                    records[index].attempts[records[index].attempts.count - 1].landed = true
                }
                if let failure = recordChange(
                    candidate.identity,
                    applied: applied,
                    landed: landed,
                    steps: records
                ) {
                    // The change landed and the record of it is one step
                    // behind, but the record on disk still holds the intent
                    // of the change, so it can still be put back.
                    notes.append(
                        "the journal could not be updated after the change: \(failure.reason)"
                    )
                }
            }

            let change = Change(
                identity: candidate.identity,
                name: candidate.name,
                baseline: entry.baseline,
                applied: applied,
                landed: landed,
                steps: records
            )
            if let index = journal.entries.firstIndex(where: { $0.identity == candidate.identity }) {
                journal.entries[index] = change
                commit(journal)
            }
            guard wrote else {
                let reason = notes.isEmpty
                    ? "\(candidate.name) already holds the yield that was asked for"
                    : notes.joined(separator: " ")
                return .skipped(reason)
            }
            return .applied(
                change,
                note: notes.isEmpty ? nil : notes.joined(separator: " ")
            )
        }

        // MARK: - Putting one back

        /// What a reconcile of one change came to.
        private enum Reconcile: Equatable {
            /// The process is gone, so there is nothing to put back.
            case gone
            /// The steps that landed were put back.
            case restored
            /// Nothing had been written, so there was nothing to put back.
            case nothingToDo
            /// A step was changed by something else and was left alone.
            case refused(String)
            /// A step could not be put back.
            case failed(String)
            /// The state could not be read, so nothing is known.
            case unknown(String)
        }

        /// The result of a reconcile:  what it came to, and the steps it put
        /// back, which are retired.
        private struct ReconcileResult {
            var outcome: Reconcile
            var retired: [Step]
        }

        /// Puts back the steps of one change that still hold what Focus
        /// wrote.
        ///
        /// Each step is judged on its own:  a step whose live value is the
        /// value Focus last wrote is put back to the value the step was
        /// found at, a step whose live value already is that value has
        /// nothing to put back, and a step whose live value is neither was
        /// changed by something else and is left alone.  The whole-state
        /// comparison this replaces refused a step that was in fact Focus's
        /// to put back, which left a process lowered with no way back.
        ///
        /// A live value that is only an older write is not Focus's work
        /// either:  after a confirmed change, the value the step held before
        /// it is a change somebody else made.
        ///
        /// Each step that is put back is retired through `persist` before
        /// the next step is put back, so the retirement reaches the disk
        /// while the restore is still going on.  `persist` returns nil when
        /// the journal reached the disk and the reason when it did not.
        /// What a step of the journal is being written down for.
        private enum RestoreIntent {
            /// The put-back is about to run, so the intent is written down
            /// before the setter runs.
            case begin
            /// The put-back landed, or the step is no longer Focus's work,
            /// so the step is retired.
            case complete
            /// The put-back did not land, so the intent is taken back and
            /// the step stays Focus's work and can be tried again.
            case cancel
        }

        private func reconcile(
            _ entry: Change,
            persist: (Step, RestoreIntent) -> String?
        ) -> ReconcileResult {
            let live: State
            switch seams.read(entry.identity) {
            case .state(let state):
                live = state
            case .gone:
                return ReconcileResult(outcome: .gone, retired: [])
            case .unknown:
                return ReconcileResult(
                    outcome: .unknown("\(entry.name) could not be read, so nothing was put back"),
                    retired: []
                )
            }
            let records = entry.pendingSteps
            guard !records.isEmpty else {
                return ReconcileResult(outcome: .nothingToDo, retired: [])
            }
            var retired: [Step] = []
            var restored = false
            var refused = false
            var ambiguous = false
            for record in records {
                guard let liveValue = ActivityFocus.value(of: record.step, in: live) else {
                    refused = true
                    continue
                }
                if liveValue == record.original {
                    // The step already holds the value it was found at, so
                    // there is nothing to put back.
                    retired.append(record.step)
                    if let reason = persist(record.step, .complete) {
                        return ReconcileResult(
                            outcome: .failed(
                                "\(entry.name) holds the value it was found at, but the journal could not be written, "
                                    + "so the record of it is not on the disk: \(reason)"
                            ),
                            retired: retired
                        )
                    }
                    continue
                }
                guard record.ownedValues.contains(liveValue) else {
                    // Somebody else changed the value after Focus applied,
                    // so it is not Focus's to put back.  The ownership of
                    // the step ends here, and the end of it is written
                    // down, so a value that happens to match an earlier
                    // write later on is not mistaken for Focus's own work
                    // and put back.
                    refused = true
                    retired.append(record.step)
                    if let reason = persist(record.step, .complete) {
                        return ReconcileResult(
                            outcome: .failed(
                                "\(entry.name) was changed by something else, but the journal could not be written, "
                                    + "so the end of its ownership is not on the disk: \(reason)"
                            ),
                            retired: retired
                        )
                    }
                    continue
                }
                if record.restoring {
                    // The journal says a put-back of this step was in
                    // flight, and the value it holds now is one Focus
                    // wrote.  The setter may never have run, or it may
                    // have run and somebody changed the value back
                    // afterwards, and the two cannot be told apart, so the
                    // value is left alone.
                    refused = true
                    ambiguous = true
                    continue
                }
                // The intent to put the step back is written down before
                // the setter runs, so a restart can tell a setter that
                // never ran from one that ran and was never written down.
                if let reason = persist(record.step, .begin) {
                    return ReconcileResult(
                        outcome: .failed(
                            "\(entry.name) could not be put back, because the intent to put it back could not be "
                                + "written to the journal: \(reason)"
                        ),
                        retired: retired
                    )
                }
                if let error = seams.write(entry.identity, record.step, record.original) {
                    // The put-back did not land, so the intent to put it back
                    // is taken back:  the value still holds what Focus wrote
                    // and the step is still Focus's work, so it can be tried
                    // again.  If the intent cannot be taken back, the next
                    // attempt cannot tell this apart from a put-back that was
                    // in flight when the app died, so the value is left alone
                    // from then on.
                    if let reason = persist(record.step, .cancel) {
                        return ReconcileResult(
                            outcome: .failed(
                                "\(entry.name) could not be put back, and the intent to put it back could not be "
                                    + "taken back from the journal, so the value is left alone from now on: \(reason)"
                            ),
                            retired: retired
                        )
                    }
                    switch error {
                    case .notPermitted(let why):
                        return ReconcileResult(
                            outcome: .failed(
                                "\(entry.name) could not be put back because the permission to change it is gone: \(why)"
                            ),
                            retired: retired
                        )
                    case .failed(let why):
                        return ReconcileResult(
                            outcome: .failed("\(entry.name) could not be put back: \(why)"),
                            retired: retired
                        )
                    }
                }
                restored = true
                retired.append(record.step)
                // The retirement is written down before the next step is put
                // back, so a restart cannot mistake a later manual change
                // for Focus's work.
                if let reason = persist(record.step, .complete) {
                    return ReconcileResult(
                        outcome: .failed(
                            "\(entry.name) was put back, but the journal could not be written, "
                                + "so the record of it is not on the disk: \(reason)"
                        ),
                        retired: retired
                    )
                }
            }
            if ambiguous {
                return ReconcileResult(
                    outcome: .refused(
                        "\(entry.name) was left alone, because the journal says a put-back of it was in flight and the "
                            + "value it holds now cannot be told apart from a change somebody else made"
                    ),
                    retired: retired
                )
            }
            if refused {
                return ReconcileResult(
                    outcome: .refused(
                        "\(entry.name) was changed by something else since Focus applied, so it was left alone"
                    ),
                    retired: retired
                )
            }
            return ReconcileResult(
                outcome: restored ? .restored : .nothingToDo,
                retired: retired
            )
        }

        /// Marks one step as retired in the journal and writes the journal
        /// to the disk.
        ///
        /// It returns nil when the journal reached the disk and the reason
        /// when it did not, so a retirement that did not reach the disk is
        /// reported rather than left in memory only.
        private func retire(
            _ step: Step,
            of identity: Identity,
            in journal: inout Journal
        ) -> String? {
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else {
                return "the journal no longer holds the record of this change"
            }
            journal.entries[index] = retire([step], in: withSteps(journal.entries[index]))
            return commit(journal)
        }

        /// Marks one step as being put back and writes the journal to the
        /// disk.
        ///
        /// The intent is written down before the setter runs, so a restart
        /// can tell a setter that never ran from one that ran and was never
        /// written down.  It returns nil when the journal reached the disk
        /// and the reason when it did not.
        private func markRestoring(
            _ step: Step,
            of identity: Identity,
            in journal: inout Journal
        ) -> String? {
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else {
                return "the journal no longer holds the record of this change"
            }
            var entry = withSteps(journal.entries[index])
            guard let stepIndex = entry.steps.firstIndex(where: { $0.step == step }) else {
                return "the journal no longer holds the record of this step"
            }
            entry.steps[stepIndex].restoring = true
            journal.entries[index] = entry
            if let reason = commit(journal) {
                // The intent did not reach the disk, so it must not stay in
                // the journal in memory either:  a later write of the
                // journal would then carry a put-back that never ran, and
                // every later restore would refuse to put the value back
                // because it could not tell the two apart.
                entry.steps[stepIndex].restoring = false
                journal.entries[index] = entry
                self.journal = journal
                return reason
            }
            return nil
        }

        /// Takes back the intent to put a step back and writes the journal
        /// to the disk.
        ///
        /// It is used when the put-back did not land:  the value still holds
        /// what Focus wrote, so the step is still Focus's work and it can be
        /// tried again.  It returns nil when the journal reached the disk and
        /// the reason when it did not.
        private func cancelRestoring(
            _ step: Step,
            of identity: Identity,
            in journal: inout Journal
        ) -> String? {
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else {
                return "the journal no longer holds the record of this change"
            }
            var entry = withSteps(journal.entries[index])
            guard let stepIndex = entry.steps.firstIndex(where: { $0.step == step }) else {
                return "the journal no longer holds the record of this step"
            }
            entry.steps[stepIndex].restoring = false
            journal.entries[index] = entry
            return commit(journal)
        }

        /// The entry with its per-step records in place.
        ///
        /// A journal written before the per-step record existed carries
        /// none, so the records are rebuilt from the baseline and the
        /// applied state before a step is marked.
        private func withSteps(_ entry: Change) -> Change {
            guard entry.steps.isEmpty else { return entry }
            var updated = entry
            updated.steps = entry.pendingSteps
            return updated
        }

        /// Marks the steps that were put back as retired.
        ///
        /// A retired step is no longer Focus's work, so a change back to the
        /// value Focus wrote is not mistaken for Focus's own work and put
        /// back a second time.
        private func retire(_ steps: [Step], in entry: Change) -> Change {
            guard !steps.isEmpty else { return entry }
            var updated = entry
            for index in updated.steps.indices {
                if steps.contains(updated.steps[index].step) {
                    updated.steps[index].retired = true
                    updated.steps[index].restoring = false
                }
            }
            return updated
        }

        // MARK: - The journal on disk

        /// Why a record of a change could not be written.
        private enum RecordFailure: Equatable {
            /// The journal could not be saved.
            case saveFailed(String)
            /// The journal no longer holds the record of this change.
            ///
            /// The record is gone, so a setter that ran now would change a
            /// process with no record of what it changed.  The change does
            /// not happen.
            case entryMissing

            /// Why the record could not be written, in words.
            var reason: String {
                switch self {
                case .saveFailed(let why):
                    return why
                case .entryMissing:
                    return "the journal no longer holds the record of this change"
                }
            }
        }

        /// Records what one change did, step by step, in the journal.
        ///
        /// It returns nil when the record reached the disk and the reason
        /// when it did not.
        ///
        /// The record of this change has to be on the disk before the
        /// setter runs.  If the journal does not hold the entry for this
        /// process, the change does not happen:  a setter that ran now
        /// would change a process with no record of what it changed, and
        /// that cannot be put back.
        @discardableResult
        private func recordChange(
            _ identity: Identity,
            applied: State,
            landed: [Step],
            steps: [StepRecord]
        ) -> RecordFailure? {
            var journal = liveJournal()
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else {
                return .entryMissing
            }
            journal.entries[index].applied = applied
            journal.entries[index].landed = landed
            journal.entries[index].steps = steps
            if let reason = commit(journal) {
                return .saveFailed(reason)
            }
            return nil
        }

        /// Keeps one entry in the journal and saves it.
        @discardableResult
        private func keepEntry(_ entry: Change, in journal: inout Journal) -> String? {
            if let index = journal.entries.firstIndex(where: { $0.identity == entry.identity }) {
                journal.entries[index] = entry
            } else {
                journal.entries.append(entry)
            }
            return commit(journal)
        }

        private func removeEntry(for identity: Identity) {
            var journal = liveJournal()
            journal.entries.removeAll { $0.identity == identity }
            commit(journal)
        }
    }
}
