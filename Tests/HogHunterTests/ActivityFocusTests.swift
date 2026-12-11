import XCTest
@testable import HogHunter

/// The Activity Focus engine, driven entirely by doubles.
///
/// Nothing here touches a real process:  the read, the write and the journal
/// are all supplied by the test, so a test failure is about the rules and
/// never about the machine.  The cases are the ones the review asked for:
/// an unknown baseline, a refused restore, a partial two-step failure, a
/// crash between the journal and the write, a crash between the setter and
/// the next save, a journal that cannot be written, a journal that cannot be
/// read, a boot that cannot be identified, and a manual change made after
/// Focus applied.
///
/// The later review added four more:  a record that went missing between the
/// first save and the setter, a read that failed rather than answered, a
/// second change to a process this session already changed, and a step that
/// was put back and retired.
final class ActivityFocusTests: XCTestCase {
    /// The machine the controller believes it is acting on.
    private final class FakeMachine {
        /// The live state of each process, by identity.
        var states: [ActivityFocus.Identity: ActivityFocus.State] = [:]
        /// How many reads have been asked of each identity.
        var readCounts: [ActivityFocus.Identity: Int] = [:]
        /// When an identity is named here, the reads after the given count
        /// answer this way instead of the live state.
        ///
        /// It is how a test says that a read failed, or that the process is
        /// gone, at one point and not at another.  A read that fails is not
        /// the same thing as a process that is gone, and the rules treat the
        /// two differently.
        var readAnswers: [ActivityFocus.Identity: (after: Int, answer: ActivityFocus.Reading)] = [:]
        /// Every write that landed, in order.
        var writes: [(identity: ActivityFocus.Identity, step: ActivityFocus.Step, value: Int)] = []
        /// The journal as it stood when each write was attempted, in order.
        ///
        /// It is how a test says that a record was on the disk before the
        /// setter ran.
        var journalsAtWrite: [ActivityFocus.Journal] = []
        /// The journal as it stood when the last write was attempted.
        var journalAtLastWrite: ActivityFocus.Journal?
        /// Every journal the controller saved, in order.
        var savedJournals: [ActivityFocus.Journal] = []
        /// How many saves were attempted, successful or not.
        var saveAttempts = 0
        /// When set, every save fails with this reason.
        var saveFailure: String?
        /// When set, the save fails once this many saves have landed.
        var saveFailsAfter: Int?
        /// When set, the save with this number fails.
        ///
        /// It counts every save that was attempted, so a test can name the
        /// save it wants to fail and let the ones before it land.
        var saveFailsOnAttempt: Int?
        /// A write that fails once the given number of writes to that entry
        /// have already landed, with the error it reports.
        var failures: [String: (after: Int, error: ActivityFocus.WriteError)] = [:]
        /// How many writes each entry has taken.
        var writeCounts: [String: Int] = [:]
        /// The steps Focus may not change, with the reason.
        ///
        /// The gate is asked of each step on its own, so a step that could
        /// not be put back is named by itself and the other step still goes
        /// through.
        var notReversible: [String: String] = [:]
        /// The boot the machine is in.
        var bootID = "boot-1"
        /// The journal the machine starts with.
        var journal = ActivityFocus.Journal(bootID: "boot-1", entries: [])

        func writeKey(_ identity: ActivityFocus.Identity, _ step: ActivityFocus.Step) -> String {
            "\(identity.pid)-\(step.rawValue)"
        }

        func controller(journalIsUnreadable: Bool = false) -> ActivityFocus.Controller {
            let machine = self
            let seams = ActivityFocus.Seams(
                read: { identity in
                    machine.readCounts[identity, default: 0] += 1
                    let count = machine.readCounts[identity, default: 0]
                    if let answer = machine.readAnswers[identity], count > answer.after {
                        return answer.answer
                    }
                    guard let state = machine.states[identity] else { return .gone }
                    return .state(state)
                },
                write: { identity, step, value in
                    machine.journalAtLastWrite = machine.savedJournals.last
                    machine.journalsAtWrite.append(machine.savedJournals.last ?? machine.journal)
                    let name = machine.writeKey(identity, step)
                    machine.writeCounts[name, default: 0] += 1
                    if let failure = machine.failures[name],
                       machine.writeCounts[name, default: 0] > failure.after {
                        return failure.error
                    }
                    machine.writes.append((identity, step, value))
                    var state = machine.states[identity]
                        ?? ActivityFocus.State(nice: nil, darwinBackground: nil)
                    switch step {
                    case .nice: state.nice = value
                    case .darwinBackground: state.darwinBackground = value == 1
                    }
                    machine.states[identity] = state
                    return nil
                },
                saveJournal: { journal in
                    machine.saveAttempts += 1
                    if let reason = machine.saveFailure { return reason }
                    if let attempt = machine.saveFailsOnAttempt,
                       machine.saveAttempts == attempt {
                        return "the journal could not be written"
                    }
                    if let limit = machine.saveFailsAfter,
                       machine.savedJournals.count >= limit {
                        return "the journal could not be written"
                    }
                    machine.savedJournals.append(journal)
                    return nil
                },
                reversibility: { identity, step in
                    if let reason = machine.notReversible[machine.writeKey(identity, step)] {
                        return .notReversible(reason: reason)
                    }
                    return .reversible
                },
                bootID: { machine.bootID }
            )
            return ActivityFocus.Controller(
                seams: seams,
                journal: machine.journal,
                journalIsUnreadable: journalIsUnreadable
            )
        }
    }

    private func identity(_ pid: pid_t, start: UInt64 = 100, uid: uid_t = 501) -> ActivityFocus.Identity {
        ActivityFocus.Identity(pid: pid, startTime: start, uid: uid)
    }

    private func candidate(
        _ pid: pid_t,
        name: String = "Helper",
        excluded: Bool = false,
        reason: String? = nil
    ) -> ActivityFocus.Candidate {
        ActivityFocus.Candidate(
            identity: identity(pid),
            name: name,
            isExcluded: excluded,
            exclusionReason: reason
        )
    }

    private func normalState(nice: Int = 0, background: Bool = false) -> ActivityFocus.State {
        ActivityFocus.State(nice: nice, darwinBackground: background)
    }

    private func temporaryFolder() -> URL {
        URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter.tests.focus.\(UUID().uuidString)")
    }

    // MARK: - What may be changed at all

    func testTheTargetIsNeverChanged() {
        let machine = FakeMachine()
        let target = identity(10)
        machine.states[target] = normalState()
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: target,
            strength: .moderate,
            candidates: [ActivityFocus.Candidate(
                identity: target,
                name: "Target",
                isExcluded: false,
                exclusionReason: nil
            )]
        )

        XCTAssertEqual(outcomes.count, 1)
        XCTAssertTrue(machine.writes.isEmpty, "the target was written to")
        if case .skipped = outcomes[0] {} else {
            XCTFail("the target should have been skipped, got \(outcomes[0])")
        }
    }

    func testAnExcludedCandidateIsSkippedAndNamed() {
        let machine = FakeMachine()
        machine.states[identity(20)] = normalState()
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(20, name: "WindowServer", excluded: true, reason: "system process")]
        )

        XCTAssertTrue(machine.writes.isEmpty)
        guard case .skipped(let reason) = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertEqual(reason, "system process")
    }

    func testAProcessWhoseBaselineIsUnknownIsNotChanged() {
        let machine = FakeMachine()
        // The nice value could not be read, so it could not be put back.
        machine.states[identity(30)] = ActivityFocus.State(nice: nil, darwinBackground: false)
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(30, name: "Unknown")]
        )

        XCTAssertTrue(machine.writes.isEmpty, "a process with an unknown baseline was written to")
        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
    }

    func testTheBackgroundClassIsLeftAloneWhenItCannotBeRead() {
        let machine = FakeMachine()
        machine.states[identity(30)] = ActivityFocus.State(nice: 0, darwinBackground: nil)
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(30, name: "HalfKnown")]
        )

        XCTAssertEqual(machine.writes.count, 1, "only the nice step should have been written")
        XCTAssertEqual(machine.writes.first?.step, .nice)
    }

    // MARK: - Applying

    func testMildFocusWritesOnlyTheNiceStep() {
        let machine = FakeMachine()
        machine.states[identity(40)] = normalState()
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(40, name: "Helper")]
        )

        XCTAssertEqual(machine.writes.count, 1)
        XCTAssertEqual(machine.writes.first?.step, .nice)
        XCTAssertEqual(machine.writes.first?.value, 5)
        guard case .applied = outcomes[0] else {
            return XCTFail("expected an applied outcome, got \(outcomes[0])")
        }
    }

    func testModerateFocusWritesBothStepsAndTheJournalRecordsThem() {
        let machine = FakeMachine()
        machine.states[identity(40)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(40, name: "Helper")]
        )

        XCTAssertEqual(machine.writes.map(\.step), [.nice, .darwinBackground])
        let entry = controller.journal.entries.first
        XCTAssertEqual(entry?.landed, [.nice, .darwinBackground])
        XCTAssertEqual(entry?.baseline.nice, 0)
        XCTAssertEqual(entry?.applied.nice, 10)
        XCTAssertEqual(entry?.applied.darwinBackground, true)
    }

    func testTheJournalIsWrittenBeforeTheFirstWrite() {
        let machine = FakeMachine()
        machine.states[identity(40)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(40, name: "Helper")]
        )

        let atFirstWrite = machine.journalAtLastWrite
        XCTAssertEqual(atFirstWrite?.entries.count, 1, "the journal carried no entry when the first write happened")
        XCTAssertEqual(atFirstWrite?.entries.first?.name, "Helper")
    }

    // MARK: - The intent, written before the setter runs

    func testTheIntentIsRecordedBeforeTheSetterRuns() {
        let machine = FakeMachine()
        machine.states[identity(41)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(41, name: "Helper")]
        )

        let record = machine.journalAtLastWrite?.entries.first?.steps.first
        XCTAssertEqual(record?.step, .nice)
        XCTAssertEqual(record?.original, 0, "the value it was found at was not recorded")
        let attempt = record?.attempts.first
        XCTAssertEqual(attempt?.from, 0, "the value it was found at was not recorded")
        XCTAssertEqual(attempt?.to, 5, "the value about to be written was not recorded")
        XCTAssertEqual(attempt?.landed, false, "the record was written after the setter ran")
    }

    func testACrashRightAfterTheSetterIsPutBackByRecovery() {
        let machine = FakeMachine()
        // The crash left the process holding the value Focus wrote and the
        // journal holding the intent that was written before the setter ran.
        machine.states[identity(110)] = normalState(nice: 5)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(110),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(),
                landed: [],
                steps: [ActivityFocus.StepRecord(
                    step: .nice,
                    original: 0,
                    attempts: [ActivityFocus.Attempt(from: 0, to: 5, landed: false)]
                )]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .restored = outcomes[0] else {
            return XCTFail("expected a restore, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[identity(110)]?.nice, 0, "the process was not put back")
        XCTAssertTrue(controller.journal.entries.isEmpty)
    }

    func testACrashBetweenTwoStepsPutsBackOnlyTheStepThatLanded() {
        let machine = FakeMachine()
        // The crash left the nice step landed and the background step not
        // started, so only the nice step has to be put back.
        machine.states[identity(111)] = normalState(nice: 10, background: false)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(111),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 10),
                landed: [.nice],
                steps: [
                    ActivityFocus.StepRecord(
                        step: .nice,
                        original: 0,
                        attempts: [ActivityFocus.Attempt(from: 0, to: 10, landed: true)]
                    ),
                    ActivityFocus.StepRecord(
                        step: .darwinBackground,
                        original: 0,
                        attempts: [ActivityFocus.Attempt(from: 0, to: 1, landed: false)]
                    ),
                ]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .restored = outcomes[0] else {
            return XCTFail("expected a restore, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.writes.count, 1, "a step that never landed was written to")
        XCTAssertEqual(machine.writes.first?.step, .nice)
        XCTAssertEqual(machine.writes.first?.value, 0)
        XCTAssertEqual(machine.states[identity(111)]?.nice, 0)
    }

    func testACrashAfterTheBackgroundSetterIsPutBackByRecovery() {
        let machine = FakeMachine()
        // The crash came after the background setter landed and before its
        // next save, so the journal holds the intent of that step but not
        // the fact that it landed.  The live process still holds the
        // background class Focus wrote.
        machine.states[identity(113)] = normalState(nice: 10, background: true)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(113),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 10),
                landed: [.nice],
                steps: [
                    ActivityFocus.StepRecord(
                        step: .nice,
                        original: 0,
                        attempts: [ActivityFocus.Attempt(from: 0, to: 10, landed: true)]
                    ),
                    ActivityFocus.StepRecord(
                        step: .darwinBackground,
                        original: 0,
                        attempts: [ActivityFocus.Attempt(from: 0, to: 1, landed: false)]
                    ),
                ]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .restored = outcomes[0] else {
            return XCTFail("expected a restore, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.writes.count, 2, "both landed steps should have been put back")
        XCTAssertEqual(machine.states[identity(113)]?.nice, 0, "the nice value was left lowered")
        XCTAssertEqual(
            machine.states[identity(113)]?.darwinBackground,
            false,
            "the background class was left set"
        )
        XCTAssertTrue(controller.journal.entries.isEmpty)
    }

    func testARestorePutsBackOneStepAndLeavesTheOtherAlone() {
        let machine = FakeMachine()
        machine.states[identity(51)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(51, name: "Helper")]
        )
        // Somebody else changed the nice value after Focus applied, so that
        // step is not Focus's to put back.
        machine.states[identity(51)] = ActivityFocus.State(nice: 3, darwinBackground: true)

        let outcomes = controller.restoreAll()

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a refusal, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[identity(51)]?.nice, 3, "a manual change was overwritten")
        XCTAssertEqual(
            machine.states[identity(51)]?.darwinBackground,
            false,
            "the step Focus wrote was not put back"
        )
        XCTAssertEqual(controller.journal.entries.count, 1, "the entry was dropped instead of reported")
    }

    func testAStepThatNeverLandedIsNotPutBack() {
        let machine = FakeMachine()
        // The intent was written down and the crash came before the setter
        // ran, so the process still holds the value it was found at.
        machine.states[identity(112)] = normalState()
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(112),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(),
                landed: [],
                steps: [ActivityFocus.StepRecord(
                    step: .nice,
                    original: 0,
                    attempts: [ActivityFocus.Attempt(from: 0, to: 5, landed: false)]
                )]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "a step that never landed was written to")
        XCTAssertTrue(controller.journal.entries.isEmpty)
    }

    // MARK: - Failing part way

    func testAPartialTwoStepFailurePutsBackTheStepThatLanded() {
        let machine = FakeMachine()
        machine.states[identity(50)] = normalState()
        // The background class cannot be written, so the second step fails.
        machine.failures[machine.writeKey(identity(50), .darwinBackground)] = (
            after: 0,
            error: .failed("operation not permitted")
        )
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(50, name: "Helper")]
        )

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a failure, got \(outcomes[0])")
        }
        // The nice step landed and was put back, so the process is as it was.
        XCTAssertEqual(machine.states[identity(50)]?.nice, 0, "the nice value was left lowered")
        XCTAssertTrue(controller.journal.entries.isEmpty, "a failed change stayed in the journal")
    }

    func testARestoreThatIsRefusedKeepsTheEntryInTheJournal() {
        let machine = FakeMachine()
        machine.states[identity(60)] = normalState()
        // The first write lands; every later write to that entry is refused.
        machine.failures[machine.writeKey(identity(60), .nice)] = (
            after: 1,
            error: .failed("operation not permitted")
        )
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(60, name: "Helper")]
        )
        XCTAssertEqual(controller.journal.entries.count, 1)

        let outcomes = controller.restoreAll()

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a failed restore, got \(outcomes[0])")
        }
        XCTAssertEqual(controller.journal.entries.count, 1, "a refused restore dropped the entry")
        XCTAssertEqual(machine.states[identity(60)]?.nice, 5, "the state should still be the one Focus wrote")
    }

    // MARK: - A journal that cannot be written

    func testAFailedJournalSavePreventsTheChange() {
        let machine = FakeMachine()
        machine.states[identity(61)] = normalState()
        machine.saveFailure = "the disk is full"
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(61, name: "Helper")]
        )

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a failure, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "a process was changed with no record of it")
    }

    func testAFailedJournalSaveAfterTheChangeIsReported() {
        let machine = FakeMachine()
        machine.states[identity(62)] = normalState()
        // The intent is written down, and the save that follows the setter
        // fails, so the record on disk is one step behind.
        machine.saveFailsAfter = 2
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(62, name: "Helper")]
        )

        guard case .applied(let change, let note) = outcomes[0] else {
            return XCTFail("expected an applied outcome, got \(outcomes[0])")
        }
        XCTAssertNotNil(note, "a journal that could not be saved was not reported")
        XCTAssertEqual(change.landed, [.nice])
    }

    // MARK: - A journal that cannot be read

    func testAMissingJournalIsNotAnUnreadableOne() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        guard case .missing = store.contents() else {
            return XCTFail("a journal that is not there was not reported as missing")
        }
        XCTAssertFalse(store.load().isUnreadable)

        // A file that is there but holds something that is not a journal.
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "not a journal".write(to: store.url, atomically: true, encoding: .utf8)

        guard case .unreadable = store.contents() else {
            return XCTFail("a journal that cannot be read was not reported as unreadable")
        }
        XCTAssertTrue(store.load().isUnreadable, "an unreadable journal was handed over as an empty one")

        // A journal that is there and can be read.
        XCTAssertNil(store.save(ActivityFocus.Journal(bootID: "boot-1", entries: [])))
        guard case .journal = store.contents() else {
            return XCTFail("a journal that can be read was not reported as a journal")
        }
        XCTAssertFalse(store.load().isUnreadable)
    }

    func testAnUnreadableJournalStopsEveryChange() {
        let machine = FakeMachine()
        machine.states[identity(70)] = normalState()
        let controller = machine.controller(journalIsUnreadable: true)

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(70, name: "Helper")]
        )

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "a process was changed while the journal was unreadable")
    }

    func testAnUnreadableJournalIsNotErased() {
        let machine = FakeMachine()
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(71),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        let controller = machine.controller(journalIsUnreadable: true)

        _ = controller.restoreAll()

        XCTAssertTrue(machine.writes.isEmpty, "a process was written to while the journal was unreadable")
        XCTAssertEqual(
            machine.savedJournals.count,
            0,
            "the unreadable journal was overwritten"
        )
    }

    // MARK: - A boot that cannot be identified

    func testAnUnknownBootIsNotAUsableBoot() {
        let machine = FakeMachine()
        machine.bootID = ActivityFocus.unknownBootID
        machine.states[identity(80)] = normalState()
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(80, name: "Helper")]
        )

        XCTAssertTrue(machine.writes.isEmpty, "a process was changed under an unknown boot")
        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
    }

    func testAnUnknownBootRestoresNothing() {
        let machine = FakeMachine()
        machine.bootID = ActivityFocus.unknownBootID
        machine.states[identity(81)] = normalState(nice: 5)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(81),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.restoreAll()

        XCTAssertTrue(machine.writes.isEmpty, "a process was written to under an unknown boot")
        XCTAssertEqual(outcomes.count, 1, "the refusal was not reported")
        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
    }

    func testTheJournalStoreRefusesAnUnknownBoot() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        let reason = store.save(ActivityFocus.Journal(bootID: ActivityFocus.unknownBootID, entries: []))

        XCTAssertNotNil(reason, "a journal for an unknown boot was written")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: store.url.path),
            "a journal for an unknown boot reached the disk"
        )
    }

    // MARK: - A manual change after the fact

    func testAManualChangeAfterApplyIsNotOverwritten() {
        let machine = FakeMachine()
        machine.states[identity(70)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(70, name: "Helper")]
        )
        // Somebody else changed the process after Focus applied.
        machine.states[identity(70)] = normalState(nice: 3)

        let outcomes = controller.restoreAll()

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a refusal, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[identity(70)]?.nice, 3, "a manual change was overwritten")
        XCTAssertEqual(controller.journal.entries.count, 1, "the entry was dropped instead of reported")
    }

    func testRestoreOnlyPutsBackWhatFocusChanged() {
        let machine = FakeMachine()
        machine.states[identity(80)] = normalState()
        machine.states[identity(81)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(80, name: "Helper")]
        )
        let outcomes = controller.restoreAll()

        XCTAssertEqual(outcomes.count, 1)
        XCTAssertFalse(
            machine.writes.contains { $0.identity.pid == 81 },
            "a process Focus never changed was written to"
        )
    }

    // MARK: - A process that could not be put back

    func testAProcessThatCouldNotBePutBackIsNotWrittenTo() {
        let machine = FakeMachine()
        machine.states[identity(90)] = normalState()
        machine.notReversible[machine.writeKey(identity(90), .nice)] =
            "the process is owned by another user"
        machine.notReversible[machine.writeKey(identity(90), .darwinBackground)] =
            "the process is owned by another user"
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(90, name: "Helper")]
        )

        guard case .notReversible = outcomes[0] else {
            return XCTFail("expected a refusal, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "a process that could not be put back was written to")
    }

    func testAPermissionLostAfterTheChangeIsNotAKnownRefusal() {
        let machine = FakeMachine()
        machine.states[identity(120)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(120, name: "Helper")]
        )
        // The permission to change the process is gone by the time it is put
        // back, which is a different thing from a change that was known to
        // be irreversible before it was made.
        machine.failures[machine.writeKey(identity(120), .nice)] = (
            after: 1,
            error: .notPermitted("not permitted")
        )

        let outcomes = controller.restoreAll()

        guard case .failed(let reason) = outcomes[0] else {
            return XCTFail("expected a failure, got \(outcomes[0])")
        }
        XCTAssertTrue(
            reason.contains("permission"),
            "the lost permission was not named: \(reason)"
        )
        XCTAssertEqual(controller.journal.entries.count, 1, "the entry was dropped")
        XCTAssertEqual(machine.states[identity(120)]?.nice, 5, "the state should still be the one Focus wrote")
    }

    // MARK: - A recycled pid

    func testARecycledPidIsNeverRestored() {
        let machine = FakeMachine()
        machine.states[identity(90)] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(90, name: "Helper")]
        )
        // The pid now belongs to something else, so the read finds nothing.
        machine.states.removeValue(forKey: identity(90))

        let outcomes = controller.restoreAll()

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertTrue(controller.journal.entries.isEmpty, "a recycled pid stayed in the journal")
        XCTAssertEqual(machine.writes.count, 1, "a recycled pid was written to")
    }

    func testAJournalFromAnotherBootIsNotUsedToMeasureAChange() {
        let machine = FakeMachine()
        let helper = identity(96)
        // The process holds the value the previous boot left it at.
        machine.states[helper] = normalState(nice: 5)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-0",
            entries: [ActivityFocus.Change(
                identity: helper,
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        machine.bootID = "boot-1"
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(96, name: "Helper")]
        )

        // The record of the previous boot is not this session's work, so
        // the change is measured from the value the process holds now.
        XCTAssertEqual(
            machine.writes.map(\.value),
            [10],
            "the change was not measured from the value the process holds now: \(machine.writes)"
        )
        XCTAssertFalse(outcomes.isEmpty, "the change was not reported: \(outcomes)")

        // And the record this session writes holds the value the process
        // was found at now, so a later restore puts it back to that.
        let written = machine.savedJournals.last?.entries.first { $0.identity == helper }
        XCTAssertEqual(
            written?.baseline.nice,
            5,
            "the record kept the baseline of another boot: "
                + "\(written?.baseline ?? ActivityFocus.State(nice: nil, darwinBackground: nil))"
        )
    }

    func testAJournalFromAnotherBootIsNeverRestored() {
        let machine = FakeMachine()
        machine.states[identity(95)] = normalState()
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-0",
            entries: [ActivityFocus.Change(
                identity: identity(95),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        machine.bootID = "boot-1"
        let controller = machine.controller()

        let outcomes = controller.restoreAll()

        XCTAssertTrue(outcomes.isEmpty, "a journal from another boot was restored")
        XCTAssertTrue(machine.writes.isEmpty, "a journal from another boot wrote to a process")
    }

    // MARK: - The journal on disk

    func testTheJournalStoreWritesItsFirstFileAndReadsItBack() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        XCTAssertNil(store.save(ActivityFocus.Journal(bootID: "boot-1", entries: [])))

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.url.path),
            "the first journal was not written"
        )
        XCTAssertEqual(store.load().journal.bootID, "boot-1")
    }

    func testTheJournalStoreKeepsTheLastJournalItWasGiven() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        XCTAssertNil(store.save(ActivityFocus.Journal(bootID: "boot-1", entries: [])))
        XCTAssertNil(store.save(ActivityFocus.Journal(bootID: "boot-2", entries: [])))

        XCTAssertEqual(store.load().journal.bootID, "boot-2")
    }

    func testTheJournalStoreReportsAFailedSave() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        // A file where the journal folder should be, so the folder cannot be
        // created and the journal cannot be written.
        try? FileManager.default.createDirectory(
            at: folder.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data().write(to: folder)
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        let reason = store.save(ActivityFocus.Journal(bootID: "boot-1", entries: []))

        XCTAssertNotNil(reason, "a save that could not happen was not reported")
    }

    // MARK: - Recovery after a crash

    func testRecoveryPutsBackAStepThatLandedBeforeTheCrash() {
        let machine = FakeMachine()
        // The crash left the journal with the nice step landed and nothing
        // else done, and the process still holds the value Focus wrote.
        machine.states[identity(100)] = normalState(nice: 5)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(100),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .restored = outcomes[0] else {
            return XCTFail("expected a restore, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[identity(100)]?.nice, 0, "the process was not put back")
        XCTAssertTrue(controller.journal.entries.isEmpty)
    }

    func testRecoveryDropsAnEntryThatWasNeverWritten() {
        let machine = FakeMachine()
        machine.states[identity(101)] = normalState()
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(101),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(),
                landed: []
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "an entry that was never written caused a write")
        XCTAssertTrue(controller.journal.entries.isEmpty)
    }

    func testRecoveryReportsAProcessThatIsGone() {
        let machine = FakeMachine()
        // The journal names a process that is no longer there.
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(103),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertTrue(machine.writes.isEmpty, "a process that was gone was written to")
        XCTAssertTrue(controller.journal.entries.isEmpty, "a gone process stayed in the journal")
    }

    // MARK: - A record that went missing

    func testAMissingRecordStopsTheSetter() {
        let machine = FakeMachine()
        let helper = identity(41)
        machine.states[helper] = normalState()
        // The first read answers.  The read that the record of the change
        // depends on says the process is gone, so the journal holds no
        // record of this change by the time the setter is about to run.
        machine.readAnswers[helper] = (after: 1, answer: .gone)
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(41, name: "Helper")]
        )

        XCTAssertTrue(machine.writes.isEmpty, "a process was changed with no record of the change")
        guard case .failed = outcomes[0] else {
            return XCTFail("expected a failure, got \(outcomes[0])")
        }
    }

    func testAReadThatFailedKeepsTheRecordOfTheChange() {
        let machine = FakeMachine()
        let helper = identity(44)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(44, name: "Helper")]
        )
        XCTAssertEqual(controller.journal.entries.count, 1)

        // From now on the read of that process cannot be answered.  Nothing
        // is known about it, so the record of the change must not be thrown
        // away:  it is the only thing that says what was changed.
        machine.readAnswers[helper] = (
            after: machine.readCounts[helper] ?? 0,
            answer: .unknown
        )
        machine.states[identity(45)] = normalState()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(45, name: "Other")]
        )

        XCTAssertEqual(
            controller.journal.entries.count,
            2,
            "the record of a change was dropped because a read could not be answered"
        )
        let kept = controller.journal.entries.first { $0.identity.pid == 44 }
        XCTAssertNotNil(kept, "the record of the change was dropped")
        XCTAssertEqual(kept?.steps.first?.original, 0, "the record lost the value it was found at")
        XCTAssertEqual(
            machine.savedJournals.last?.entries.count,
            2,
            "the record was dropped from the journal on disk as well"
        )
        XCTAssertEqual(
            machine.writes.filter { $0.identity.pid == 44 }.count,
            1,
            "the process was written to a second time"
        )
    }

    func testAProcessThatIsGoneIsNotKeptInTheJournal() {
        let machine = FakeMachine()
        let helper = identity(46)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(46, name: "Helper")]
        )
        XCTAssertEqual(controller.journal.entries.count, 1)

        // The process really is gone, so there is nothing left to put back
        // and the record is dropped.
        machine.readAnswers[helper] = (
            after: machine.readCounts[helper] ?? 0,
            answer: .gone
        )
        machine.states[identity(47)] = normalState()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(47, name: "Other")]
        )

        XCTAssertEqual(
            controller.journal.entries.count,
            1,
            "a record of a process that is gone stayed in the journal"
        )
        XCTAssertNil(
            controller.journal.entries.first { $0.identity.pid == 46 },
            "a record of a process that is gone stayed in the journal"
        )
    }

    // MARK: - One record per process

    func testApplyingTwiceKeepsOneRecordAndTheWayBack() {
        let machine = FakeMachine()
        let helper = identity(48)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(48, name: "Helper")]
        )
        let second = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(48, name: "Helper")]
        )

        XCTAssertEqual(controller.journal.entries.count, 1, "the process has more than one record")
        let entry = controller.journal.entries.first
        XCTAssertEqual(entry?.steps.first?.original, 0, "the value it was found at the first time was lost")
        XCTAssertEqual(
            machine.writes.count,
            1,
            "the second change wrote again and raised the yield"
        )
        guard case .skipped = second[0] else {
            return XCTFail("expected a skip, got \(second[0])")
        }

        let outcomes = controller.restoreAll()

        guard case .restored = outcomes[0] else {
            return XCTFail("expected a restore, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[helper]?.nice, 0, "the process was not put back")
        XCTAssertEqual(machine.writes.last?.value, 0, "the process was not put back to the value it was found at")
    }

    // MARK: - A step that was put back is retired

    func testAStepThatWasPutBackIsNotPutBackAgain() {
        let machine = FakeMachine()
        let helper = identity(49)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(49, name: "Helper")]
        )
        // Somebody else changes the nice value, so that step is not Focus's
        // to put back, while the background class still is.
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)

        let first = controller.restoreAll()

        guard case .failed = first[0] else {
            return XCTFail("expected a refusal, got \(first[0])")
        }
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            false,
            "the step Focus wrote was not put back"
        )
        XCTAssertEqual(controller.journal.entries.count, 1, "the entry was dropped instead of reported")

        // The retirement is written down, so it survives a crash.
        let saved = machine.savedJournals.last
        let background = saved?.entries.first?.steps.first { $0.step == .darwinBackground }
        XCTAssertEqual(background?.retired, true, "the retirement was not written down")

        // Somebody sets the background class back to the value Focus wrote.
        // That is not Focus's work any more, so it is not put back again.
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)
        let writesBefore = machine.writes.count

        let second = controller.restoreAll()

        XCTAssertEqual(
            machine.writes.count,
            writesBefore,
            "a step that was put back was put back a second time"
        )
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            true,
            "a step that was put back was put back a second time"
        )
        // The ownership of the step somebody else changed ended at the first
        // Stop and was written down, so the second Stop has nothing left to
        // put back and the step that was put back is not put back again.
        guard case .skipped = second[0] else {
            return XCTFail("expected nothing left to put back, got \(second[0])")
        }
        XCTAssertEqual(
            controller.journal.entries.count,
            0,
            "an entry with nothing left to put back was kept in the journal"
        )
    }

    // MARK: - The gate is asked of each step on its own

    func testAStepThatCouldNotBePutBackDoesNotStopTheOtherStep() {
        let machine = FakeMachine()
        let helper = identity(50)
        machine.states[helper] = normalState()
        machine.notReversible[machine.writeKey(helper, .darwinBackground)] =
            "the background class cannot be put back"
        let controller = machine.controller()

        let outcomes = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(50, name: "Helper")]
        )

        guard case .applied(let change, let note) = outcomes[0] else {
            return XCTFail("expected an applied outcome, got \(outcomes[0])")
        }
        XCTAssertEqual(
            machine.writes.map(\.step),
            [.nice],
            "the step that could not be put back was written to"
        )
        XCTAssertEqual(change.landed, [.nice])
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            false,
            "the step that could not be put back was changed anyway"
        )
        XCTAssertNotNil(note, "the step that was left alone was not named")
        XCTAssertTrue(
            note?.contains("background class") ?? false,
            "the note did not name the step that was left alone: \(note ?? "")"
        )
    }

    // MARK: - Only the last write Focus confirmed is Focus's work

    func testAManualChangeBackToAnEarlierWriteIsLeftAlone() {
        let machine = FakeMachine()
        let helper = identity(60)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(60, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 5)

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(60, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 10)

        // Somebody puts the nice value back to the value the first change
        // wrote.  That is not the write Focus last made, so it is not
        // Focus's work to put back.
        machine.states[helper] = ActivityFocus.State(nice: 5, darwinBackground: true)

        let outcomes = controller.restoreAll()

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a refusal, got \(outcomes[0])")
        }
        XCTAssertEqual(
            machine.states[helper]?.nice,
            5,
            "a manual change back to an earlier write was overwritten"
        )
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            false,
            "the step that was Focus's own write was not put back"
        )
    }

    // MARK: - A retirement that reaches the disk

    func testARetiredStepIsStillRetiredAfterAReopen() {
        let machine = FakeMachine()
        let helper = identity(61)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(61, name: "Helper")]
        )
        // Somebody else changes the nice value, so that step is not Focus's
        // to put back, while the background class still is.
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)

        let outcomes = controller.restoreAll()

        guard case .failed = outcomes[0] else {
            return XCTFail("expected a refusal, got \(outcomes[0])")
        }
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            false,
            "the step Focus wrote was not put back"
        )

        // The retirement is on the disk, not only in memory.
        let onDisk = machine.savedJournals.last
        let record = onDisk?.entries.first?.steps.first { $0.step == .darwinBackground }
        XCTAssertEqual(record?.retired, true, "the retirement did not reach the disk")

        // A reopen reads the disk, and the step is still retired there, so a
        // manual change back to the value Focus wrote is not put back again.
        machine.journal = onDisk ?? machine.journal
        let reopened = machine.controller()
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)
        _ = reopened.restoreAll()

        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            true,
            "a manual change back to the value Focus wrote was put back a second time"
        )
    }

    func testARetirementThatReachedTheDiskSurvivesAFailedFinalSave() {
        let machine = FakeMachine()
        let helper = identity(62)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(62, name: "Helper")]
        )
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)

        // The restore writes the journal four times:  the ownership of the
        // step somebody else changed ends, the intent to put the other step
        // back is written down, that step is put back and its retirement is
        // written down, and the journal is written at the end.  The save
        // that carries the retirement lands and the save after it does not,
        // so the disk has to carry the retirement on its own.
        let savesBefore = machine.saveAttempts
        machine.saveFailsOnAttempt = savesBefore + 4

        let outcomes = controller.restoreAll()

        // The save that carried the retirement landed and the save after it
        // did not, so the retirement on the disk came from the save that
        // carried it and not from the last one.
        XCTAssertGreaterThan(
            machine.saveAttempts,
            machine.savedJournals.count,
            "the save after the one that carried the retirement did not fail, "
                + "so this test did not prove the retirement reached the disk on its own"
        )

        let onDisk = machine.savedJournals.last
        let record = onDisk?.entries.first?.steps.first { $0.step == .darwinBackground }
        XCTAssertEqual(record?.retired, true, "the retirement did not reach the disk")
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .failed(let reason) = outcome else { return false }
                return reason.contains("journal")
            },
            "the failed save was not reported: \(outcomes)"
        )
    }

    func testAFailedFinalSaveIsReported() {
        let machine = FakeMachine()
        let helper = identity(64)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(64, name: "Helper")]
        )
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)

        // The restore writes the journal four times:  the ownership of the
        // step somebody else changed ends, the intent to put the other step
        // back is written down, that step is put back and its retirement is
        // written down, and the journal is written at the end.  The failure
        // that has to be reported is the last of those four, so the earlier
        // three have to land.
        let savesBefore = machine.saveAttempts
        machine.saveFailsOnAttempt = savesBefore + 4

        let outcomes = controller.restoreAll()

        // The failure that has to be reported is the one about the save at
        // the end, and it says so.  A failure about any other save is a
        // different thing, and a test that cannot tell them apart does not
        // prove that the last one is reported.
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .failed(let reason) = outcome else { return false }
                return reason.contains("the record of what was put back is not on the disk")
            },
            "the failed final save was not reported: \(outcomes)"
        )
    }

    func testARetirementThatCouldNotBeSavedIsReported() {
        let machine = FakeMachine()
        let helper = identity(63)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(63, name: "Helper")]
        )
        machine.states[helper] = ActivityFocus.State(nice: 3, darwinBackground: true)

        // The disk is full from here on, so the retirement cannot be
        // written down.
        machine.saveFailure = "the disk is full"

        let outcomes = controller.restoreAll()

        guard case .failed(let reason) = outcomes[0] else {
            return XCTFail("expected a failure, got \(outcomes[0])")
        }
        XCTAssertTrue(
            reason.contains("journal"),
            "the failed save was not named: \(reason)"
        )

        // The disk does not claim a retirement that never reached it.
        let onDisk = machine.savedJournals.last
        let record = onDisk?.entries.first?.steps.first { $0.step == .darwinBackground }
        XCTAssertEqual(
            record?.retired,
            false,
            "the disk claims a retirement that was never written"
        )
    }

    // MARK: - A journal written before the attempt list existed

    func testAJournalWrittenBeforeTheAttemptListIsStillRead() {
        let folder = temporaryFolder()
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let legacy = """
        {
          "bootID": "boot-1",
          "entries": [
            {
              "identity": { "pid": 52, "startTime": 100, "uid": 501 },
              "name": "Helper",
              "baseline": { "nice": 0, "darwinBackground": false },
              "applied": { "nice": 10, "darwinBackground": false },
              "landed": ["nice"],
              "steps": [
                { "step": "nice", "original": 0, "intended": 10, "landed": true }
              ]
            }
          ]
        }
        """
        try? legacy.write(to: store.url, atomically: true, encoding: .utf8)

        let loaded = store.load()

        XCTAssertFalse(loaded.isUnreadable, "a journal written before the attempt list was not read")
        let entry = loaded.journal.entries.first
        XCTAssertEqual(entry?.steps.count, 1)
        let attempt = entry?.steps.first?.attempts.first
        XCTAssertEqual(attempt?.from, 0, "the value it was found at was lost")
        XCTAssertEqual(attempt?.to, 10, "the value it was written to was lost")
        XCTAssertEqual(attempt?.landed, true, "the write was lost")
        XCTAssertEqual(entry?.pendingSteps.count, 1, "the old record was not turned into work to do")
    }

    func testRecoveryLeavesAManualChangeAlone() {
        let machine = FakeMachine()
        machine.states[identity(102)] = normalState(nice: 4)
        machine.journal = ActivityFocus.Journal(
            bootID: "boot-1",
            entries: [ActivityFocus.Change(
                identity: identity(102),
                name: "Helper",
                baseline: normalState(),
                applied: normalState(nice: 5),
                landed: [.nice]
            )]
        )
        let controller = machine.controller()

        let outcomes = controller.recover()

        guard case .skipped = outcomes[0] else {
            return XCTFail("expected a skip, got \(outcomes[0])")
        }
        XCTAssertEqual(machine.states[identity(102)]?.nice, 4, "a manual change was overwritten")
        XCTAssertEqual(controller.journal.entries.count, 1, "the entry was dropped instead of reported")
    }

    // MARK: - The ownership of a step somebody else changed

    func testAMismatchEndsTheOwnershipOfThatStep() {
        let machine = FakeMachine()
        let helper = identity(110)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(110, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 5)

        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(110, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 10)

        // Somebody puts the value back to the write before the last one.
        // That is not the write Focus last made, so it is not Focus's work.
        machine.states[helper] = ActivityFocus.State(nice: 5, darwinBackground: true)

        let outcomes = controller.restoreAll()

        XCTAssertEqual(machine.states[helper]?.nice, 5, "a manual change was overwritten")
        XCTAssertEqual(
            machine.states[helper]?.darwinBackground,
            false,
            "the step with no definite mismatch was not put back"
        )
        let record = machine.savedJournals.last?.entries.first?.steps.first { $0.step == .nice }
        XCTAssertEqual(record?.retired, true, "the ownership of the step did not end on the disk")
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .failed(let reason) = outcome else { return false }
                return reason.contains("something else")
            },
            "the mismatch was not reported: \(outcomes)"
        )
    }

    func testTheOwnershipIsNotReclaimedAfterAReopen() {
        let machine = FakeMachine()
        let helper = identity(111)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(111, name: "Helper")]
        )
        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(111, name: "Helper")]
        )
        machine.states[helper] = ActivityFocus.State(nice: 5, darwinBackground: true)
        _ = controller.restoreAll()

        // The end of the ownership is on the disk, so a reopen reads it.
        machine.journal = machine.savedJournals.last ?? machine.journal
        let reopened = machine.controller()
        machine.states[helper] = ActivityFocus.State(nice: 10, darwinBackground: false)
        let writesBefore = machine.writes.count

        _ = reopened.recover()

        XCTAssertEqual(machine.states[helper]?.nice, 10, "a manual change was overwritten after a reopen")
        XCTAssertEqual(machine.writes.count, writesBefore, "the step was written to after a reopen")
    }

    func testASecondStopWithoutAReopenLeavesTheManualValueAlone() {
        let machine = FakeMachine()
        let helper = identity(112)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(112, name: "Helper")]
        )
        _ = controller.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(112, name: "Helper")]
        )
        machine.states[helper] = ActivityFocus.State(nice: 5, darwinBackground: true)
        _ = controller.restoreAll()

        let writesBefore = machine.writes.count
        _ = controller.restoreAll()

        XCTAssertEqual(machine.states[helper]?.nice, 5, "the second Stop overwrote a manual change")
        XCTAssertEqual(machine.writes.count, writesBefore, "the second Stop wrote to the process")
    }

    func testAnUnknownReadKeepsTheOwnershipRetriable() {
        let machine = FakeMachine()
        let helper = identity(113)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(113, name: "Helper")]
        )

        // The read cannot be answered, so nothing is known about the value.
        machine.readAnswers[helper] = (after: 0, answer: .unknown)

        _ = controller.restoreAll()

        let record = machine.savedJournals.last?.entries.first?.steps.first { $0.step == .nice }
        XCTAssertNotEqual(
            record?.retired,
            true,
            "an unknown read ended the ownership of the step, so it cannot be tried again"
        )
        XCTAssertEqual(
            controller.journal.entries.count,
            1,
            "the entry was dropped instead of kept for another try"
        )
    }

    func testAFailedRestoreOfAStillOwnedValueKeepsTheOwnershipRetriable() {
        let machine = FakeMachine()
        let helper = identity(114)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(114, name: "Helper")]
        )

        // The permission to change the value is gone, so the step is not
        // put back and the ownership of it has to stay.
        machine.failures[machine.writeKey(helper, .nice)] =
            (after: 0, error: .notPermitted("the permission is gone"))

        _ = controller.restoreAll()

        let record = machine.savedJournals.last?.entries.first?.steps.first { $0.step == .nice }
        XCTAssertNotEqual(
            record?.retired,
            true,
            "a failed restore ended the ownership of the step, so it cannot be tried again"
        )
        XCTAssertEqual(
            controller.journal.entries.count,
            1,
            "the entry was dropped instead of kept for another try"
        )

        // The permission comes back, and the value is put back this time:
        // the intent that says a put-back is in flight was taken back when
        // the put-back did not land, so the step was still Focus's work.
        machine.failures.removeValue(forKey: machine.writeKey(helper, .nice))
        let retried = controller.restoreAll()

        XCTAssertEqual(machine.states[helper]?.nice, 0, "the step was not put back on the retry")
        XCTAssertTrue(
            retried.contains { outcome in
                guard case .restored = outcome else { return false }
                return true
            },
            "the retry did not put the step back: \(retried)"
        )
    }

    // MARK: - The intent of a put-back that is in flight

    func testTheIntentToPutABackIsOnTheDiskBeforeTheSetterRuns() {
        let machine = FakeMachine()
        let helper = identity(115)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(115, name: "Helper")]
        )
        machine.writes.removeAll()
        machine.journalsAtWrite.removeAll()

        _ = controller.restoreAll()

        var everyWriteHadItsIntentOnDisk = !machine.writes.isEmpty
        for (index, write) in machine.writes.enumerated() {
            let atWrite = machine.journalsAtWrite[index]
            let record = atWrite.entries.first?.steps.first { $0.step == write.step }
            if record?.restoring != true { everyWriteHadItsIntentOnDisk = false }
        }
        XCTAssertTrue(
            everyWriteHadItsIntentOnDisk,
            "the intent to put a step back was not on the disk before the setter ran"
        )
    }

    func testAFailedIntentSaveStopsThePutBack() {
        let machine = FakeMachine()
        let helper = identity(116)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(116, name: "Helper")]
        )
        machine.writes.removeAll()

        // The save that carries the intent does not reach the disk.
        machine.saveFailsOnAttempt = machine.saveAttempts + 1

        let outcomes = controller.restoreAll()

        XCTAssertTrue(machine.writes.isEmpty, "the setter ran without the intent on the disk")
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .failed(let reason) = outcome else { return false }
                return reason.contains("intent")
            },
            "the failed intent save was not reported: \(outcomes)"
        )
    }

    func testAFailedIntentSaveLeavesTheStepRetriable() {
        let machine = FakeMachine()
        let helper = identity(118)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(118, name: "Helper")]
        )
        machine.writes.removeAll()

        // The save that carries the intent does not reach the disk, so
        // the put-back does not run.
        machine.saveFailsOnAttempt = machine.saveAttempts + 1
        _ = controller.restoreAll()

        // The journal must not say a put-back is in flight when the
        // setter never ran, because a later restore could not tell that
        // apart from a put-back that ran and was never written down, and
        // would refuse to put the value back for good.
        let onDisk = machine.savedJournals.last
        let record = onDisk?.entries.first?.steps.first { $0.step == .nice }
        XCTAssertEqual(
            record?.restoring,
            false,
            "the journal says a put-back is in flight: \(onDisk?.entries ?? [])"
        )

        // So the next restore puts the value back the way it was found.
        machine.saveFailsOnAttempt = nil
        machine.writes.removeAll()
        let outcomes = controller.restoreAll()

        XCTAssertEqual(
            machine.writes.map(\.value),
            [0],
            "the value was not put back on the next restore: \(machine.writes)"
        )
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .restored = outcome else { return false }
                return true
            },
            "the next restore did not report the put-back: \(outcomes)"
        )
    }

    func testAPutBackInFlightIsNotOverwrittenAfterAManualChange() {
        let machine = FakeMachine()
        let helper = identity(117)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(117, name: "Helper")]
        )

        // The setter runs and the retirement that follows it does not reach
        // the disk, so the app dies with the intent on the disk and the
        // value already put back.
        machine.saveFailsAfter = machine.savedJournals.count + 1
        _ = controller.restoreAll()

        let onDisk = machine.savedJournals.last
        let record = onDisk?.entries.first?.steps.first { $0.step == .nice }
        XCTAssertEqual(record?.restoring, true, "the intent was not on the disk")
        XCTAssertEqual(machine.states[helper]?.nice, 0, "the step was not put back")

        // Somebody changes the value back to the one Focus wrote, and the
        // app is opened again.
        machine.saveFailsAfter = nil
        machine.journal = onDisk ?? machine.journal
        let reopened = machine.controller()
        machine.states[helper] = ActivityFocus.State(nice: 5, darwinBackground: true)
        let niceWritesBefore = machine.writes.filter { $0.identity == helper && $0.step == .nice }.count

        _ = reopened.recover()

        XCTAssertEqual(
            machine.states[helper]?.nice,
            5,
            "a manual change was overwritten after a put-back that was in flight"
        )
        XCTAssertEqual(
            machine.writes.filter { $0.identity == helper && $0.step == .nice }.count,
            niceWritesBefore,
            "the step was written to after a put-back that was in flight"
        )
    }

    /// A fresh write of a step ends a put-back of that step that was
    /// still in flight.
    ///
    /// The intent to put a step back can be left on the disk when the
    /// journal could not be written after the setter failed, or when the
    /// app died between the intent and the setter.  A later write of the
    /// same step supersedes that put-back, so the record must not keep
    /// the flag:  a restore that sees it refuses to put the value back,
    /// and the process stays at the priority Focus gave it for good.
    func testAFreshWriteEndsAPutBackThatWasInFlight() {
        let machine = FakeMachine()
        let helper = identity(119)
        machine.states[helper] = normalState()
        let controller = machine.controller()

        _ = controller.apply(
            target: identity(10),
            strength: .mild,
            candidates: [candidate(119, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 5, "the first change did not land")

        // The put-back fails and the intent to take it back cannot be
        // written, so the disk is left saying a put-back is in flight
        // while the value still holds what Focus wrote.
        let key = machine.writeKey(helper, .nice)
        machine.failures[key] = (
            after: machine.writeCounts[key] ?? 0,
            error: .failed("the setter failed")
        )
        machine.saveFailsAfter = machine.savedJournals.count + 1
        _ = controller.restoreAll()

        let onDisk = machine.savedJournals.last
        XCTAssertEqual(
            onDisk?.entries.first?.steps.first { $0.step == .nice }?.restoring,
            true,
            "the intent was not left on the disk: \(onDisk?.entries ?? [])"
        )
        XCTAssertEqual(machine.states[helper]?.nice, 5, "the value did not hold what Focus wrote")

        // The app is opened again and Focus writes the step once more.
        machine.saveFailsAfter = nil
        machine.failures.removeValue(forKey: key)
        machine.journal = onDisk ?? machine.journal
        let reopened = machine.controller()

        _ = reopened.apply(
            target: identity(10),
            strength: .moderate,
            candidates: [candidate(119, name: "Helper")]
        )
        XCTAssertEqual(machine.states[helper]?.nice, 10, "the fresh write did not land")

        // The fresh write ends the put-back that was in flight, so the
        // value can be put back the way it was found.
        let outcomes = reopened.restoreAll()

        XCTAssertEqual(machine.states[helper]?.nice, 0, "the value was not put back: \(machine.writes)")
        XCTAssertTrue(
            outcomes.contains { outcome in
                guard case .restored = outcome else { return false }
                return true
            },
            "the restore did not report the put-back: \(outcomes)"
        )
    }
}
