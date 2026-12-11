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
///  - Nothing is written that cannot be undone.  Each change records the
///    state it found and the state it wrote, and the restore puts back the
///    state it found.
///  - Each step stands on its own.  The nice value and the Darwin background
///    class are separate steps with separate baselines and separate
///    restores, so a step whose baseline cannot be trusted is left alone
///    while the other step still goes through.  A process that qualifies for
///    neither step is not changed at all.
///  - A manual change made after Focus applied is never overwritten.  The
///    restore checks that the live state is still the state Focus wrote, and
///    refuses when it is not.
///  - A pid that has been recycled is never restored.  An identity carries
///    the pid, the start time and the owner, and all three have to match.
///  - The journal is written before the change, so a crash in between leaves
///    a record that recovery can reconcile against the live state.
///
/// The write path is not activated from this file.  Every write goes through
/// the injected `write` seam, so a test drives it with a double and nothing
/// here reaches a real priority change on its own.
enum ActivityFocus {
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
        case applied(Change)
        /// The process was put back the way it was found.
        case restored(String)
        /// The process was not changed, with the reason.
        case skipped(String)
        /// The change was attempted and could not be completed.
        case failed(String)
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
        /// reason when it did not.
        var write: (Identity, Step, Int) -> String?
        /// Saves the journal.  It is called before a write and after a
        /// restore, so the record on disk is never behind the change.
        var saveJournal: (Journal) -> Void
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

        init(seams: Seams, journal: Journal) {
            self.seams = seams
            self.journal = journal
        }

        /// The journal, with the entries that belong to this boot.
        ///
        /// An entry from another boot is dropped rather than restored, and a
        /// change whose process is gone or recycled is dropped as well.
        func liveJournal() -> Journal {
            let boot = seams.bootID()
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
            let boot = seams.bootID()
            guard journal.bootID == boot else {
                return Journal(bootID: boot, entries: [])
            }
            return Journal(bootID: boot, entries: journal.entries)
        }

        /// Puts the journal in memory and on disk in one step.
        ///
        /// The in-memory copy is what the next step reads, so a step that
        /// lands is recorded before the step after it looks at the journal.
        private func commit(_ journal: Journal) {
            self.journal = journal
            seams.saveJournal(journal)
        }

        /// Applies Focus to the competitors of one target.
        ///
        /// A candidate that is excluded is skipped and named.  A candidate
        /// whose baseline cannot be read is skipped too, because Focus does
        /// not make a change it cannot undo exactly.  A candidate that
        /// qualifies for no step at all is skipped with that reason.
        func apply(target: Identity, strength: Strength, candidates: [Candidate]) -> [Outcome] {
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
            var outcomes: [Outcome] = []
            var journal = bootJournal()
            var kept: [Change] = []
            for entry in journal.entries {
                let outcome = restore(entry)
                outcomes.append(outcome)
                if case .failed = outcome {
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
        /// state is still what Focus wrote is restored.  A change whose live
        /// state no longer matches is left alone and reported, because a
        /// manual change after the fact is not Focus's to overwrite.
        func recover() -> [Outcome] {
            var outcomes: [Outcome] = []
            var journal = bootJournal()
            var kept: [Change] = []
            for entry in journal.entries {
                guard let live = seams.read(entry.identity) else {
                    outcomes.append(.skipped("\(entry.name) is gone, so there is nothing to put back"))
                    continue
                }
                if live == entry.applied {
                    let outcome = restore(entry)
                    outcomes.append(outcome)
                    if case .failed = outcome {
                        kept.append(entry)
                    }
                    continue
                }
                outcomes.append(
                    .skipped("\(entry.name) was changed by something else since Focus applied, so it was left alone")
                )
                kept.append(entry)
            }
            journal.entries = kept
            commit(journal)
            return outcomes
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
            journal.entries.append(
                Change(
                    identity: candidate.identity,
                    name: candidate.name,
                    baseline: baseline,
                    applied: baseline,
                    landed: []
                )
            )
            commit(journal)

            var applied = baseline
            var landed: [Step] = []
            for step in steps {
                let value: Int
                switch step {
                case .nice:
                    guard let nice = baseline.nice else { continue }
                    value = strength.niceValue(from: nice)
                case .darwinBackground:
                    value = 1
                }
                if let reason = seams.write(candidate.identity, step, value) {
                    // A step that failed does not leave the process half
                    // changed:  the steps that did land are put back before
                    // the change is reported.
                    let partial = Change(
                        identity: candidate.identity,
                        name: candidate.name,
                        baseline: baseline,
                        applied: applied,
                        landed: landed
                    )
                    if !landed.isEmpty, case .failed = restore(partial) {
                        // The step that landed could not be put back, so the
                        // entry stays in the journal for a later attempt.
                        return .failed("\(candidate.name): \(reason)")
                    }
                    removeEntry(for: candidate.identity)
                    return .failed("\(candidate.name): \(reason)")
                }
                switch step {
                case .nice: applied.nice = value
                case .darwinBackground: applied.darwinBackground = value == 1
                }
                landed.append(step)
                updateEntry(candidate.identity, applied: applied, landed: landed)
            }

            return .applied(
                Change(
                    identity: candidate.identity,
                    name: candidate.name,
                    baseline: baseline,
                    applied: applied,
                    landed: landed
                )
            )
        }

        // MARK: - Putting one back

        /// Puts one process back the way Focus found it.
        ///
        /// The steps are undone in the reverse order they landed, and each
        /// step is put back only while the live state still holds what Focus
        /// wrote.  A live state that does not match means something else
        /// changed the process, and that change is not Focus's to overwrite.
        private func restore(_ entry: Change) -> Outcome {
            guard let live = seams.read(entry.identity) else {
                return .skipped("\(entry.name) is gone, so there is nothing to put back")
            }
            guard live == entry.applied else {
                return .failed(
                    "\(entry.name) was changed by something else since Focus applied, so it was left alone"
                )
            }
            guard !entry.landed.isEmpty else {
                return .skipped("\(entry.name) was never written, so there is nothing to put back")
            }

            for step in entry.landed.reversed() {
                let value: Int
                switch step {
                case .nice:
                    guard let nice = entry.baseline.nice else {
                        return .failed("\(entry.name) had no nice value to put back")
                    }
                    value = nice
                case .darwinBackground:
                    guard let background = entry.baseline.darwinBackground else {
                        return .failed("\(entry.name) had no background class to put back")
                    }
                    value = background ? 1 : 0
                }
                if let reason = seams.write(entry.identity, step, value) {
                    return .failed("\(entry.name) could not be put back: \(reason)")
                }
            }

            return .restored("\(entry.name) was put back the way it was found")
        }

        // MARK: - The journal on disk

        private func removeEntry(for identity: Identity) {
            var journal = liveJournal()
            journal.entries.removeAll { $0.identity == identity }
            commit(journal)
        }

        private func updateEntry(_ identity: Identity, applied: State, landed: [Step]) {
            var journal = bootJournal()
            guard let index = journal.entries.firstIndex(where: { $0.identity == identity }) else { return }
            journal.entries[index].applied = applied
            journal.entries[index].landed = landed
            commit(journal)
        }
    }
}
