import XCTest
@testable import HogHunter

/// The Activity Focus engine, driven entirely by doubles.
///
/// Nothing here touches a real process:  the read, the write and the journal
/// are all supplied by the test, so a test failure is about the rules and
/// never about the machine.  The cases are the ones the review asked for:
/// an unknown baseline, a refused restore, a partial two-step failure, a
/// crash between the journal and the write, and a manual change made after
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
        /// A write that fails once the given number of writes to that entry
        /// have already landed, with the reason it reports.
        var failures: [String: (after: Int, reason: String)] = [:]
        /// How many writes each entry has taken.
        var writeCounts: [String: Int] = [:]
        /// The boot the machine is in.
        var bootID = "boot-1"
        /// The journal the machine starts with.
        var journal = ActivityFocus.Journal(bootID: "boot-1", entries: [])

        func writeKey(_ identity: ActivityFocus.Identity, _ step: ActivityFocus.Step) -> String {
            "\(identity.pid)-\(step.rawValue)"
        }

        func controller() -> ActivityFocus.Controller {
            let machine = self
            let seams = ActivityFocus.Seams(
                read: { identity in machine.states[identity] },
                write: { identity, step, value in
                    machine.journalAtLastWrite = machine.savedJournals.last
                    let name = machine.writeKey(identity, step)
                    machine.writeCounts[name, default: 0] += 1
                    if let failure = machine.failures[name],
                       machine.writeCounts[name, default: 0] > failure.after {
                        return failure.reason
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
                saveJournal: { journal in machine.savedJournals.append(journal) },
                bootID: { machine.bootID }
            )
            return ActivityFocus.Controller(seams: seams, journal: machine.journal)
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

    // MARK: - Failing part way

    func testAPartialTwoStepFailurePutsBackTheStepThatLanded() {
        let machine = FakeMachine()
        machine.states[identity(50)] = normalState()
        // The background class cannot be written, so the second step fails.
        machine.failures[machine.writeKey(identity(50), .darwinBackground)] = (after: 0, reason: "operation not permitted")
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
        machine.failures[machine.writeKey(identity(60), .nice)] = (after: 1, reason: "operation not permitted")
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
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter.tests.focus.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        store.save(ActivityFocus.Journal(bootID: "boot-1", entries: []))

        XCTAssertTrue(
            FileManager.default.fileExists(atPath: store.url.path),
            "the first journal was not written"
        )
        XCTAssertEqual(store.load().bootID, "boot-1")
    }

    func testTheJournalStoreKeepsTheLastJournalItWasGiven() {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("hoghunter.tests.focus.\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ActivityFocusJournalStore(url: folder.appendingPathComponent("focus-journal.json"))

        store.save(ActivityFocus.Journal(bootID: "boot-1", entries: []))
        store.save(ActivityFocus.Journal(bootID: "boot-2", entries: []))

        XCTAssertEqual(store.load().bootID, "boot-2")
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
