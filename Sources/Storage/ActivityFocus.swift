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
///  - Nothing is written that cannot be undone.  A process whose change is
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
///  - The intent is written down before the setter runs.  Every step records
///    the value it was found at and the value it is about to write, so a
///    crash in the window between the setter landing and the next save still
///    leaves a record that says what changed and what it was changed from.
///  - A journal that cannot be written stops the change it was meant to
///    record, because a change with no record cannot be put back.
///  - A journal that cannot be read is not an empty journal.  It may name
///    changes that were never put back, so nothing is changed and nothing is
///    erased until it is dealt with.
///  - A boot that cannot be identified is not a boot the journal can be
///    trusted against, so nothing is changed and nothing is restored.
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

    /// Whether a change to a process could be put back exactly.
    ///
    /// This is a different question from the read.  The read says what the
    /// state is;  this says whether Focus is allowed to change it at all.
    /// A change that is known to be irreversible is never made, so the
    /// process is left exactly as it was found.
    enum Reversibility: Equatable {
        /// The change can be put back exactly.
        case reversible
        /// The change cannot be put back exactly, and it is known before any
        /// write:  the write must not happen at all.
        case notReversible(reason: String)
    }

    /// One step of a change, with the value it was found at and the value it
    /// was written to.
    ///
    /// The record is written down before the setter runs.  That is what
    /// makes the crash window between the setter landing and the next save
    /// survivable:  the record already says what the value was changed from
    /// and what it was changed to, so the step can be put back even though
    /// nothing was saved after it landed.
    struct StepRecord: Equatable, Codable {
        /// Which half of the priority this record is about.
        let step: Step
        /// The value the process held before Focus touched it.
        let original: Int
        /// The value Focus wrote.
        let intended: Int
        /// True when the write was seen to land.
        var landed: Bool
    }

    /// One change Focus made, recorded so it can be undone.
    struct Change: Equatable, Codable {
        /// Who was changed.
        var identity: Identity
        /// The name the change was made under, for the report.
        var name: String
        /// The state the process was found in.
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

        /// The per-step records of this change.
        ///
        /// A journal written before the per-step record existed carries none,
        /// so the records are rebuilt from the baseline and the applied
        /// state:  for a step that landed, the baseline holds what it was
        /// found at and the applied state holds what Focus wrote.
        var stepRecords: [StepRecord] {
            if !steps.isEmpty { return steps }
            return landed.compactMap { step in
                guard let original = ActivityFocus.value(of: step, in: baseline),
                      let intended = ActivityFocus.value(of: step, in: applied)
                else { return nil }
                return StepRecord(step: step, original: original, intended: intended, landed: true)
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
        /// The note is not empty when the journal could not be updated
        /// after the change.  The record on disk still holds the intent of
        /// the change, so it can still be put back.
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

    /// Everything the controller reaches the system through.
    ///
    /// Every seam is injected, so a test drives the whole controller with
    /// doubles and no test reaches a real process.
    struct Seams {
        /// Reads the live state of one identity.  It returns nil when the
        /// identity no longer matches the process table, which covers both a
        /// process that is gone and a pid that was recycled.
        var read: (Identity) -> State?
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
        /// Whether a change to this identity could be put back exactly.
        ///
        /// It is asked before anything is read and before anything is
        /// written, and it is a different question from the read.
        var reversibility: (Identity) -> Reversibility
        /// The boot this machine is in.
        var bootID: () -> String
    }

    /// Applies and undoes a Focus change.
    ///
    /// It is a reference type on purpose:  the journal lives in it, so a step
    /// that lands is recorded before the step after it looks at the journal.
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

        /// The journal, with the entries that belong to this boot.
        ///
        /// An entry from another boot is dropped rather than restored, and a
        /// change whose process is gone or recycled is dropped as well.
        func liveJournal() -> Journal {
            guard let boot = verifiedBootID else {
                return Journal(bootID: seams.bootID(), entries: [])
            }
            guard journal.bootID == boot else {
                return Journal(bootID: boot, entries: [])
            }
            let kept = journal.entries.filter { entry in
                seams.read(entry.identity) != nil
            }
            return Journal(bootID: boot, entries: kept)
        }

        /// The journal as it stands, with only the entries of this boot.
        ///
        /// This is the journal before the gone-process filter.  The restore
        /// and the recovery have to see an entry whose process is gone or
        /// recycled, so they can report that there is nothing to put back
        /// rather than dropping the entry in silence.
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
        /// journal, so the next attempt still knows about it, and reports the
        /// failure rather than claiming the process was restored.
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
            var kept: [Change] = []
            for entry in journal.entries {
                switch reconcile(entry) {
                case .gone:
                    outcomes.append(.skipped("\(entry.name) is gone, so there is nothing to put back"))
                case .nothingToDo:
                    outcomes.append(.skipped("\(entry.name) was never written, so there is nothing to put back"))
                case .restored:
                    outcomes.append(.restored("\(entry.name) was put back the way it was found"))
                case .refused(let reason):
                    outcomes.append(.failed(reason))
                    kept.append(entry)
                case .failed(let reason):
                    outcomes.append(.failed(reason))
                    kept.append(entry)
                }
            }
            journal.entries = kept
            commit(journal)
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
            var kept: [Change] = []
            for entry in journal.entries {
                switch reconcile(entry) {
                case .gone:
                    outcomes.append(.skipped("\(entry.name) is gone, so there is nothing to put back"))
                case .nothingToDo:
                    outcomes.append(.skipped("\(entry.name) was never written, so there is nothing to put back"))
                case .restored:
                    outcomes.append(.restored("\(entry.name) was put back the way it was found"))
                case .refused(let reason):
                    outcomes.append(.skipped(reason))
                    kept.append(entry)
                case .failed(let reason):
                    outcomes.append(.failed(reason))
                    kept.append(entry)
                }
            }
            journal.entries = kept
            commit(journal)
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
            // The reversibility gate is asked before anything is read.  It is
            // a different question from the read:  the read says what the
            // state is, and the gate says whether this change could ever be
            // put back.  A change that could not be put back is not made at
            // all, so nothing is written.
            if case .notReversible(let reason) = seams.reversibility(candidate.identity) {
                return .notReversible(
                    "\(candidate.name) was not changed because it could not be put back: \(reason)"
                )
            }
            guard let baseline = seams.read(candidate.identity) else {
                return .skipped("\(candidate.name) no longer matches the process it was sampled as")
            }

            // Each step is judged on its own baseline:  a process whose
            // background class cannot be read can still have its nice value
            // yielded, and the other way round.
            var steps: [Step] = []
            for step in strength.steps {
                switch step {
                case .nice:
                    guard baseline.nice != nil else { continue }
                    steps.append(step)
                case .darwinBackground:
                    guard baseline.darwinBackground != nil else { continue }
                    steps.append(step)
                }
            }
            guard !steps.isEmpty else {
                return .skipped("\(candidate.name) could not be read well enough to change it and put it back")
            }

            // The journal records the intent before the first write, so a
            // crash between the two leaves something recovery can reconcile.
            var journal = liveJournal()
            let before = journal
            journal.entries.append(
                Change(
                    identity: candidate.identity,
                    name: candidate.name,
                    baseline: baseline,
                    applied: baseline,
                    landed: [],
                    steps: []
                )
            )
            if let reason = commit(journal) {
                // The record of this change could not be written, so the
                // change must not be made:  a change with no record cannot
                // be put back.
                self.journal = before
                return .failed(
                    "\(candidate.name) was not changed because the journal could not be saved: \(reason)"
                )
            }

            var applied = baseline
            var landed: [Step] = []
            var records: [StepRecord] = []
            var note: String?

            for step in steps {
                let original: Int
                let value: Int
                switch step {
                case .nice:
                    guard let nice = baseline.nice else { continue }
                    original = nice
                    value = strength.niceValue(from: nice)
                case .darwinBackground:
                    guard let background = baseline.darwinBackground else { continue }
                    original = background ? 1 : 0
                    value = 1
                }

                // The intent is written down before the setter runs:  the
                // value to put back and the value about to be written.  A
                // crash between the two leaves a record that says exactly
                // what was changed and what it was changed from.
                records.append(
                    StepRecord(step: step, original: original, intended: value, landed: false)
                )
                if let reason = recordChange(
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
                        baseline: baseline,
                        applied: applied,
                        landed: landed,
                        steps: records
                    )
                    switch reconcile(partial) {
                    case .gone, .restored, .nothingToDo:
                        removeEntry(for: candidate.identity)
                        return .failed(
                            "\(candidate.name) was not changed because the journal could not be saved: \(reason)"
                        )
                    case .refused(let why):
                        return .failed(
                            "\(candidate.name) was partly changed and the journal could not be saved, so the entry was kept: \(reason). \(why)"
                        )
                    case .failed(let why):
                        return .failed(
                            "\(candidate.name) was partly changed and the journal could not be saved, so the entry was kept: \(why)"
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
                        baseline: baseline,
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
                    switch reconcile(partial) {
                    case .gone, .restored, .nothingToDo:
                        removeEntry(for: candidate.identity)
                    case .refused, .failed:
                        break
                    }
                    return .failed(message)
                }

                switch step {
                case .nice: applied.nice = value
                case .darwinBackground: applied.darwinBackground = value == 1
                }
                landed.append(step)
                records[records.count - 1].landed = true
                if let reason = recordChange(
                    candidate.identity,
                    applied: applied,
                    landed: landed,
                    steps: records
                ) {
                    // The change landed and the record of it is one step
                    // behind, but the record on disk still holds the intent
                    // of the change, so it can still be put back.
                    note = "the journal could not be updated after the change: \(reason)"
                }
            }

            return .applied(
                Change(
                    identity: candidate.identity,
                    name: candidate.name,
                    baseline: baseline,
                    applied: applied,
                    landed: landed,
                    steps: records
                ),
                note: note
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
        }

        /// Puts back the steps of one change that still hold what Focus
        /// wrote.
        ///
        /// Each step is judged on its own:  a step whose live value is the
        /// value Focus wrote is put back, a step whose live value is the
        /// value it was found at has nothing to put back, and a step whose
        /// live value is neither was changed by something else and is left
        /// alone.  The whole-state comparison this replaces refused a step
        /// that was in fact Focus's to put back, which left a process
        /// lowered with no way back.
        private func reconcile(_ entry: Change) -> Reconcile {
            guard let live = seams.read(entry.identity) else { return .gone }
            let records = entry.stepRecords
            guard !records.isEmpty else { return .nothingToDo }
            var restored = false
            var refused = false
            for record in records {
                guard let liveValue = ActivityFocus.value(of: record.step, in: live) else {
                    refused = true
                    continue
                }
                if liveValue == record.original { continue }
                if liveValue != record.intended {
                    refused = true
                    continue
                }
                if let error = seams.write(entry.identity, record.step, record.original) {
                    switch error {
                    case .notPermitted(let why):
                        return .failed(
                            "\(entry.name) could not be put back because the permission to change it is gone: \(why)"
                        )
                    case .failed(let why):
                        return .failed("\(entry.name) could not be put back: \(why)")
                    }
                }
                restored = true
            }
            if refused {
                return .refused(
                    "\(entry.name) was changed by something else since Focus applied, so it was left alone"
                )
            }
            return restored ? .restored : .nothingToDo
        }

        // MARK: - The journal on disk

        /// Records what one change did, step by step, in the journal.
        ///
        /// It returns nil when the record reached the disk and the reason
        /// when it did not.
        @discardableResult
        private func recordChange(
            _ identity: Identity,
            applied: State,
            landed: [Step],
            steps: [StepRecord]
        ) -> String? {
            var journal = liveJournal()
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else {
                return nil
            }
            journal.entries[index].applied = applied
            journal.entries[index].landed = landed
            journal.entries[index].steps = steps
            return commit(journal)
        }

        private func removeEntry(for identity: Identity) {
            var journal = liveJournal()
            journal.entries.removeAll { $0.identity == identity }
            commit(journal)
        }
    }
}
