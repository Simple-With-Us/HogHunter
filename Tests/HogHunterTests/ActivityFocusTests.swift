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
final class ActivityFocusTests: XCTestCase {
    /// The machine the controller believes it is acting on.
    private final class FakeMachine {
        /// The live state of each process, by identity.
        var states: [ActivityFocus.Identity: ActivityFocus.State] = [:]
        /// Every write that landed, in order.
        var writes: [(identity: ActivityFocus.Identity, step: ActivityFocus.Step, value: Int)] = []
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
        /// A write that fails once the given number of writes to that entry
        /// have already landed, with the error it reports.
        var failures: [String: (after: Int, error: ActivityFocus.WriteError)] = [:]
        /// How many writes each entry has taken.
        var writeCounts: [String: Int] = [:]
        /// The processes Focus may not change, with the reason.
        var notReversible: [ActivityFocus.Identity: String] = [:]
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
                read: { identity in machine.states[identity] },
                write: { identity, step, value in
                    machine.journalAtLastWrite = machine.savedJournals.last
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
                    if let limit = machine.saveFailsAfter,
                       machine.savedJournals.count >= limit {
                        return "the journal could not be written"
                    }
                    machine.savedJournals.append(journal)
                    return nil
                },
                reversibility: { identity in
                    if let reason = machine.notReversible[identity] {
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
        XCTAssertEqual(record?.intended, 5, "the value about to be written was not recorded")
        XCTAssertEqual(record?.landed, false, "the record was written after the setter ran")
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
                    intended: 5,
                    landed: false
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
                    ActivityFocus.StepRecord(step: .nice, original: 0, intended: 10, landed: true),
                    ActivityFocus.StepRecord(step: .darwinBackground, original: 0, intended: 1, landed: false),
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
                    ActivityFocus.StepRecord(step: .nice, original: 0, intended: 10, landed: true),
                    ActivityFocus.StepRecord(step: .darwinBackground, original: 0, intended: 1, landed: false),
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
                    intended: 5,
                    landed: false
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
        machine.notReversible[identity(90)] = "the process is owned by another user"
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
}
