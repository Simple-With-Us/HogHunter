import XCTest

@testable import HogHunter

/// The Activity Focus session and its settings, driven entirely by
/// doubles:  a fake machine behind the engine's seams and a fake clock
/// behind the session's.
///
/// Nothing here touches a real process or a real timer.  The cases are
/// the ones the issue names:  bounded scope at both strengths,
/// exclusions, a manual stop, expiry against no limit, reminder cadence,
/// reminders off, sleep, a target that exits, a permission refusal, and
/// cleanup across a restart.
final class ActivityFocusSessionTests: XCTestCase {
    // MARK: - Doubles

    /// The machine the engine believes it is acting on.
    private final class FakeMachine {
        var states: [ActivityFocus.Identity: ActivityFocus.State] = [:]
        var writes: [(identity: ActivityFocus.Identity, step: ActivityFocus.Step, value: Int)] = []
        var writeErrors: [String: ActivityFocus.WriteError] = [:]
        var notReversible: [String: String] = [:]
        var savedJournal = ActivityFocus.Journal(bootID: "boot-1", entries: [])
        var bootID = "boot-1"
        /// Models the machine the shipping app actually runs on:  an
        /// unprivileged process under the kernel's direction rule,
        /// where raising a scheduling value is allowed and lowering
        /// it back is refused.  The write seam enforces the rule, and
        /// the reversibility seam answers with the production
        /// backend's own derivation at that privilege.
        var unprivileged = false

        func key(_ identity: ActivityFocus.Identity, _ step: ActivityFocus.Step) -> String {
            "\(identity.pid)-\(step.rawValue)"
        }

        func controller(
            journal: ActivityFocus.Journal? = nil
        ) -> ActivityFocus.Controller {
            let machine = self
            let seams = ActivityFocus.Seams(
                read: { identity in
                    guard let state = machine.states[identity] else { return .gone }
                    return .state(state)
                },
                write: { identity, step, value in
                    if machine.unprivileged, step == .nice,
                       let current = machine.states[identity]?.nice, value < current {
                        // The kernel's direction rule:  a scheduling
                        // value lower than the one the process already
                        // holds is refused for an unprivileged caller,
                        // so the restore is denied even though the
                        // change that raised the value was allowed.
                        return .notPermitted("Operation not permitted")
                    }
                    if let error = machine.writeErrors[machine.key(identity, step)] {
                        return error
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
                    machine.savedJournal = journal
                    return nil
                },
                reversibility: { identity, step in
                    if machine.unprivileged {
                        // The production backend's derivation, at the
                        // privilege the shipping app runs with.
                        return ActivityFocusLiveBackend.exactRestore(
                            step: step, privileged: false
                        )
                    }
                    if let reason = machine.notReversible[machine.key(identity, step)] {
                        return .notReversible(reason: reason)
                    }
                    return .reversible
                },
                bootID: { machine.bootID }
            )
            return ActivityFocus.Controller(
                seams: seams,
                journal: journal
                    ?? ActivityFocus.Journal(bootID: machine.bootID, entries: [])
            )
        }
    }

    /// A clock the test advances by hand.  Timers fire in order when
    /// their time comes, including one whose time came during a single
    /// long advance — once, never once per missed interval.
    private final class FakeClock {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        private struct Entry {
            var fireAt: Date
            var action: () -> Void
            var cancelled = false
            var fired = false
        }
        private var entries: [Entry] = []

        var clock: ActivityFocusSession.Clock {
            ActivityFocusSession.Clock(
                now: { self.now },
                schedule: { delay, action in
                    let index = self.entries.count
                    self.entries.append(
                        Entry(fireAt: self.now.addingTimeInterval(delay), action: action)
                    )
                    return { self.entries[index].cancelled = true }
                }
            )
        }

        func advance(by seconds: TimeInterval) {
            now = now.addingTimeInterval(seconds)
            while let index = entries.indices.first(where: {
                !entries[$0].cancelled && !entries[$0].fired && entries[$0].fireAt <= now
            }) {
                entries[index].fired = true
                entries[index].action()
            }
        }
    }

    // MARK: - Fixtures

    private func identity(_ pid: pid_t, uid: uid_t = 501) -> ActivityFocus.Identity {
        ActivityFocus.Identity(pid: pid, startTime: UInt64(pid) * 1000, uid: uid)
    }

    private func candidate(
        _ id: ActivityFocus.Identity, _ name: String,
        excluded: Bool = false, reason: String? = nil
    ) -> ActivityFocus.Candidate {
        ActivityFocus.Candidate(
            identity: id, name: name, isExcluded: excluded, exclusionReason: reason
        )
    }

    private func session(
        _ machine: FakeMachine, _ clock: FakeClock
    ) -> ActivityFocusSession {
        ActivityFocusSession(controller: machine.controller(), clock: clock.clock)
    }

    /// A machine with a target and two competitors, all at rest.
    private func stockedMachine() -> (FakeMachine, ActivityFocus.Identity, ActivityFocus.Identity, ActivityFocus.Identity) {
        let machine = FakeMachine()
        let target = identity(10)
        let alpha = identity(20)
        let beta = identity(30)
        machine.states[target] = ActivityFocus.State(nice: 0, darwinBackground: false)
        machine.states[alpha] = ActivityFocus.State(nice: 0, darwinBackground: false)
        machine.states[beta] = ActivityFocus.State(nice: 2, darwinBackground: false)
        return (machine, target, alpha, beta)
    }

    // MARK: - Starting

    func testStartLowersCompetitorsAndNeverTheTarget() {
        let (machine, target, alpha, beta) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)

        let outcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha"), candidate(beta, "Beta")],
            settings: ActivityFocusSettings()
        )

        XCTAssertTrue(focus.isActive)
        XCTAssertEqual(focus.active?.target, target)
        XCTAssertEqual(focus.active?.affected.map(\.name), ["Alpha", "Beta"])
        // Mild: each competitor's scheduling value rises by 5 from where
        // it was found, and the target is never written at all.
        XCTAssertEqual(machine.states[alpha]?.nice, 5)
        XCTAssertEqual(machine.states[beta]?.nice, 7)
        XCTAssertEqual(machine.states[target]?.nice, 0)
        XCTAssertFalse(machine.writes.contains { $0.identity == target })
        XCTAssertTrue(outcomes.allSatisfy {
            if case .applied = $0 { return true }
            return false
        })
        XCTAssertTrue(
            focus.active?.affected.first?.summary.contains("+5") ?? false
        )
    }

    func testStartWhileASessionIsRunningIsRefusedAndChangesNothing() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )
        let writesBefore = machine.writes.count

        let other = identity(40)
        machine.states[other] = ActivityFocus.State(nice: 0, darwinBackground: false)
        let outcomes = focus.start(
            target: other, targetName: "Other",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )

        XCTAssertEqual(focus.active?.target, target)
        XCTAssertEqual(machine.writes.count, writesBefore)
        XCTAssertEqual(outcomes.count, 1)
        if case .skipped(let reason) = outcomes[0] {
            XCTAssertTrue(reason.contains("already prioritizing"))
        } else {
            XCTFail("a second start must be refused, got \(outcomes[0])")
        }
    }

    func testStartWithEveryCandidateExcludedStartsNothing() {
        let (machine, target, alpha, beta) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)

        let outcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [
                candidate(alpha, "Alpha", excluded: true, reason: "the foreground app"),
                candidate(beta, "Beta", excluded: true, reason: "system process"),
            ],
            settings: ActivityFocusSettings()
        )

        XCTAssertFalse(focus.isActive)
        XCTAssertTrue(machine.writes.isEmpty)
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertTrue(outcomes.allSatisfy {
            if case .skipped = $0 { return true }
            return false
        })
    }

    func testAPermissionRefusalIsSurfacedAndNothingIsChanged() {
        let (machine, target, alpha, _) = stockedMachine()
        machine.writeErrors[machine.key(alpha, .nice)] = .notPermitted("Operation not permitted")
        let clock = FakeClock()
        let focus = session(machine, clock)

        let outcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )

        XCTAssertFalse(focus.isActive)
        XCTAssertTrue(machine.writes.isEmpty)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertTrue(machine.savedJournal.entries.isEmpty)
        XCTAssertTrue(outcomes.contains {
            if case .failed(let text) = $0 { return text.contains("could not be changed") }
            return false
        })
    }

    /// Jet's case:  the background class of another process cannot be
    /// read back, so the step that would change it is refused as not
    /// reversible — and the scheduling-value step still goes through.
    func testModerateSkipsTheBackgroundStepWhenItCannotBePutBack() {
        let (machine, target, alpha, _) = stockedMachine()
        machine.states[alpha] = ActivityFocus.State(nice: 0, darwinBackground: nil)
        machine.notReversible[machine.key(alpha, .darwinBackground)] =
            "macOS cannot read another process's background scheduling class, so the change could not be put back exactly"
        let clock = FakeClock()
        let focus = session(machine, clock)
        var settings = ActivityFocusSettings()
        settings.prioritizeStrength = .moderate

        let outcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: settings
        )

        XCTAssertTrue(focus.isActive)
        XCTAssertEqual(machine.writes.count, 1)
        XCTAssertEqual(machine.writes.first?.step, .nice)
        XCTAssertEqual(machine.writes.first?.value, 10)
        XCTAssertEqual(machine.states[alpha]?.nice, 10)
        guard case .applied(_, let note) = outcomes[0] else {
            return XCTFail("expected an applied outcome, got \(outcomes[0])")
        }
        XCTAssertTrue(note?.contains("could not be put back") ?? false)
    }

    // MARK: - Unprivileged permissions

    /// The machine the shipping app runs on is unprivileged, and the
    /// kernel's direction rule lets it raise a competitor's scheduling
    /// value while refusing to lower it back:  a change made at
    /// 0 → +5 could not be put back at End Priority, even for the
    /// owner's own process.  This double models that machine — the
    /// apply write would succeed and the restore write is denied —
    /// so the only safe behavior is to refuse the change before any
    /// write, at both strengths, and write nothing at all.
    func testAnUnprivilegedMachineIsRefusedBeforeAnyWrite() {
        let (machine, target, alpha, beta) = stockedMachine()
        machine.unprivileged = true
        let clock = FakeClock()
        let focus = session(machine, clock)

        let outcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha"), candidate(beta, "Beta")],
            settings: ActivityFocusSettings()
        )

        XCTAssertFalse(focus.isActive)
        XCTAssertTrue(
            machine.writes.isEmpty,
            "a change whose restore is denied must never be written"
        )
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertEqual(machine.states[beta]?.nice, 2)
        XCTAssertTrue(machine.savedJournal.entries.isEmpty)
        XCTAssertEqual(outcomes.count, 2)
        XCTAssertTrue(outcomes.allSatisfy {
            if case .notReversible = $0 { return true }
            return false
        })

        var moderate = ActivityFocusSettings()
        moderate.prioritizeStrength = .moderate
        let moderateOutcomes = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha"), candidate(beta, "Beta")],
            settings: moderate
        )

        XCTAssertFalse(focus.isActive)
        XCTAssertTrue(machine.writes.isEmpty)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertEqual(machine.states[beta]?.nice, 2)
        XCTAssertTrue(moderateOutcomes.allSatisfy {
            if case .notReversible = $0 { return true }
            return false
        })
    }

    /// The derivation itself, pinned:  the scheduling-value step is
    /// reversible only for a privileged process, because its restore
    /// lowers the value;  the background step is not reversible at
    /// either privilege, because its baseline cannot be read.
    func testExactRestoreDerivation() {
        guard case .notReversible = ActivityFocusLiveBackend.exactRestore(
            step: .nice, privileged: false
        ) else {
            return XCTFail("an unprivileged app cannot put a scheduling value back")
        }
        XCTAssertEqual(
            ActivityFocusLiveBackend.exactRestore(step: .nice, privileged: true),
            .reversible
        )
        guard case .notReversible = ActivityFocusLiveBackend.exactRestore(
            step: .darwinBackground, privileged: false
        ) else {
            return XCTFail("the background class cannot be put back unprivileged")
        }
        guard case .notReversible = ActivityFocusLiveBackend.exactRestore(
            step: .darwinBackground, privileged: true
        ) else {
            return XCTFail("the background class cannot be put back even privileged: its baseline cannot be read")
        }
    }

    // MARK: - Stopping

    func testStopPutsBackExactlyWhatWasChanged() {
        let (machine, target, alpha, beta) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha"), candidate(beta, "Beta")],
            settings: ActivityFocusSettings()
        )

        let outcomes = focus.stop()

        XCTAssertFalse(focus.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertEqual(machine.states[beta]?.nice, 2)
        XCTAssertTrue(machine.savedJournal.entries.isEmpty)
        XCTAssertTrue(outcomes.allSatisfy {
            if case .restored = $0 { return true }
            return false
        })
    }

    func testStopReportsARefusedRestoreAndLeavesTheManualValueAlone() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )
        // Somebody else changes the value while Focus is running.
        machine.states[alpha] = ActivityFocus.State(nice: 9, darwinBackground: false)

        let outcomes = focus.stop()

        XCTAssertFalse(focus.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 9)
        XCTAssertTrue(outcomes.contains {
            if case .failed = $0 { return true }
            return false
        })
        // The entry is kept:  the change was never put back, and the
        // record of it is not lost.
        XCTAssertEqual(machine.savedJournal.entries.count, 1)
    }

    func testTargetExitEndsTheSessionAndPutsTheRestBack() {
        let (machine, target, alpha, beta) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha"), candidate(beta, "Beta")],
            settings: ActivityFocusSettings()
        )
        machine.states[target] = nil

        focus.checkTarget()

        XCTAssertFalse(focus.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertEqual(machine.states[beta]?.nice, 2)
        XCTAssertTrue(focus.endNote?.contains("Target") ?? false)
    }

    // MARK: - Duration

    func testExpiryEndsTheSessionAndRestores() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        var settings = ActivityFocusSettings()
        settings.durationMinutes = 30
        settings.remindersEnabled = false
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: settings
        )

        clock.advance(by: 29 * 60)
        XCTAssertTrue(focus.isActive)
        clock.advance(by: 61)
        XCTAssertFalse(focus.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertTrue(focus.endNote?.contains("time limit") ?? false)
    }

    func testNoLimitNeverExpires() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        var settings = ActivityFocusSettings()
        settings.remindersEnabled = false
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: settings
        )

        clock.advance(by: 100_000 * 60)
        XCTAssertTrue(focus.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 5)
    }

    // MARK: - Reminders

    private func reminderSettings() -> ActivityFocusSettings {
        var settings = ActivityFocusSettings()
        settings.reminderIntervalMinutes = 30
        return settings
    }

    func testRemindersArriveOnCadenceAndChangeNothing() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: reminderSettings()
        )
        let writesAtStart = machine.writes.count

        clock.advance(by: 30 * 60)
        XCTAssertTrue(focus.reminderPending)
        XCTAssertEqual(focus.remindersShown, 1)
        // The reminder itself wrote nothing.
        XCTAssertEqual(machine.writes.count, writesAtStart)

        focus.keepPrioritizing()
        XCTAssertFalse(focus.reminderPending)
        clock.advance(by: 29 * 60)
        XCTAssertFalse(focus.reminderPending)
        clock.advance(by: 61)
        XCTAssertTrue(focus.reminderPending)
        XCTAssertEqual(focus.remindersShown, 2)
        XCTAssertEqual(machine.writes.count, writesAtStart)
    }

    func testNoSecondReminderWhileOneIsShowing() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: reminderSettings()
        )

        clock.advance(by: 30 * 60)
        XCTAssertTrue(focus.reminderPending)
        clock.advance(by: 180 * 60)
        XCTAssertTrue(focus.reminderPending)
        XCTAssertEqual(focus.remindersShown, 1)
    }

    func testNoReminderBurstAfterSleep() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: reminderSettings()
        )

        // One long advance stands in for the Mac sleeping through
        // several intervals:  exactly one reminder is waiting.
        clock.advance(by: 95 * 60)
        XCTAssertTrue(focus.reminderPending)
        XCTAssertEqual(focus.remindersShown, 1)
    }

    func testRemindersOffMeansNone() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        var settings = reminderSettings()
        settings.remindersEnabled = false
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: settings
        )

        clock.advance(by: 600 * 60)
        XCTAssertEqual(focus.remindersShown, 0)
        XCTAssertFalse(focus.reminderPending)
        XCTAssertTrue(focus.isActive)
    }

    func testStoppingFromTheReminderRestores() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: reminderSettings()
        )
        clock.advance(by: 30 * 60)
        XCTAssertTrue(focus.reminderPending)

        _ = focus.stopFromReminder()

        XCTAssertFalse(focus.isActive)
        XCTAssertFalse(focus.reminderPending)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
    }

    // MARK: - Restart

    func testRecoveryAcrossARestartRestoresAndResumesNothing() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let first = session(machine, clock)
        _ = first.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )
        XCTAssertEqual(machine.states[alpha]?.nice, 5)

        // A new run over the journal the first one saved.
        let second = ActivityFocusSession(
            controller: machine.controller(journal: machine.savedJournal),
            clock: clock.clock
        )
        let outcomes = second.recoverOnLaunch()

        XCTAssertFalse(second.isActive)
        XCTAssertEqual(machine.states[alpha]?.nice, 0)
        XCTAssertTrue(outcomes.contains {
            if case .restored = $0 { return true }
            return false
        })
    }

    // MARK: - Settings

    func testSettingsRoundTripWithEveryValueIndependent() {
        let defaults = UserDefaults(suiteName: "hh278-\(UUID().uuidString)")!
        var settings = ActivityFocusSettings()
        settings.tameStrength = .gentle
        settings.prioritizeStrength = .moderate
        settings.durationMinutes = 45
        settings.remindersEnabled = false
        settings.reminderIntervalMinutes = 15
        settings.save(to: defaults)
        XCTAssertEqual(ActivityFocusSettings.load(from: defaults), settings)

        // Changing one stored value changes only that setting.
        defaults.set(
            ProcessControl.TameStrength.strong.rawValue,
            forKey: HogStore.Key.focusTameStrength
        )
        let reloaded = ActivityFocusSettings.load(from: defaults)
        XCTAssertEqual(reloaded.tameStrength, .strong)
        XCTAssertEqual(reloaded.prioritizeStrength, .moderate)
        XCTAssertEqual(reloaded.durationMinutes, 45)
        XCTAssertEqual(reloaded.remindersEnabled, false)
        XCTAssertEqual(reloaded.reminderIntervalMinutes, 15)
    }

    func testDefaultsAreTheShippedBehavior() {
        let settings = ActivityFocusSettings()
        // Tame at its current behavior, Prioritize at the engine's
        // default, no time limit, reminders on at the suggested
        // starting interval.
        XCTAssertEqual(settings.tameStrength, .strong)
        XCTAssertEqual(settings.prioritizeStrength, .mild)
        XCTAssertNil(settings.durationMinutes)
        XCTAssertTrue(settings.remindersEnabled)
        XCTAssertEqual(settings.reminderIntervalMinutes, 30)
    }

    func testTameStrengthParameters() {
        XCTAssertEqual(ProcessControl.TameStrength.gentle.requestedValue, 10)
        XCTAssertFalse(ProcessControl.TameStrength.gentle.usesBackgroundScheduling)
        XCTAssertEqual(ProcessControl.TameStrength.moderate.requestedValue, 20)
        XCTAssertFalse(ProcessControl.TameStrength.moderate.usesBackgroundScheduling)
        XCTAssertEqual(ProcessControl.TameStrength.strong.requestedValue, 20)
        XCTAssertTrue(ProcessControl.TameStrength.strong.usesBackgroundScheduling)
    }

    /// A session keeps the strength it started with:  a later start is
    /// where a changed setting takes effect, never the running session.
    func testASessionKeepsItsStartingStrengthUntilItIsRestarted() {
        let (machine, target, alpha, _) = stockedMachine()
        let clock = FakeClock()
        let focus = session(machine, clock)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: ActivityFocusSettings()
        )
        XCTAssertEqual(focus.active?.strength, .mild)
        XCTAssertEqual(machine.states[alpha]?.nice, 5)
        _ = focus.stop()

        var stronger = ActivityFocusSettings()
        stronger.prioritizeStrength = .moderate
        machine.notReversible[machine.key(alpha, .darwinBackground)] = "not reversible here"
        machine.states[alpha] = ActivityFocus.State(nice: 0, darwinBackground: nil)
        _ = focus.start(
            target: target, targetName: "Target",
            candidates: [candidate(alpha, "Alpha")], settings: stronger
        )
        XCTAssertEqual(focus.active?.strength, .moderate)
        XCTAssertEqual(machine.states[alpha]?.nice, 10)
    }

    // MARK: - Copy

    /// The strength words, checked against the rule for them:  a plain
    /// lead saying whose priority moves and which way, the technical
    /// line under it with the real parameters, and never a percentage
    /// or the internal scheduling word in the interface.
    func testStrengthCopyLeadsWithDirectionAndNamesTheMechanism() {
        for strength in ProcessControl.TameStrength.allCases {
            XCTAssertTrue(strength.lead.hasPrefix("\(strength == .gentle ? "Gentle" : strength == .moderate ? "Moderate" : "Strong") Tame:"))
            XCTAssertTrue(strength.lead.contains("Lowers this app's CPU priority"))
            XCTAssertTrue(strength.lead.contains("other apps get CPU time first"))
            XCTAssertTrue(strength.technicalDetail.hasPrefix("CPU scheduling adjustment:"))
        }
        XCTAssertTrue(ProcessControl.TameStrength.gentle.technicalDetail.contains("+10"))
        XCTAssertTrue(ProcessControl.TameStrength.moderate.technicalDetail.contains("+20"))
        XCTAssertTrue(ProcessControl.TameStrength.strong.technicalDetail.contains("+20"))
        XCTAssertTrue(
            ProcessControl.TameStrength.strong.technicalDetail
                .contains("macOS background scheduling")
        )

        for strength in ActivityFocus.Strength.allCases {
            XCTAssertTrue(strength.lead.contains("The chosen app keeps its priority"))
            XCTAssertTrue(strength.lead.contains("Eligible competing processes are lowered"))
            XCTAssertTrue(strength.technicalDetail.hasPrefix("CPU scheduling adjustment"))
        }
        XCTAssertTrue(ActivityFocus.Strength.mild.technicalDetail.contains("+5"))
        XCTAssertTrue(ActivityFocus.Strength.moderate.technicalDetail.contains("+10"))
        XCTAssertTrue(
            ActivityFocus.Strength.moderate.technicalDetail
                .contains("macOS background scheduling")
        )

        let allCopy =
            ProcessControl.TameStrength.allCases.map { $0.lead + $0.technicalDetail }
            + ActivityFocus.Strength.allCases.map { $0.lead + $0.technicalDetail }
        for text in allCopy {
            XCTAssertFalse(text.contains("%"), text)
            XCTAssertFalse(text.lowercased().contains("nice"), text)
        }
    }
}

/// Whether Prioritize may be offered at all, answered by the live
/// backend's own derivation:  the interface's unavailable state is
/// rendered from `startAvailability`, and `startAvailability` is
/// `exactRestore` read over the strength's own steps, so the state
/// tested here is the state the app presents — not a copy of it.
final class FocusStartAvailabilityTests: XCTestCase {
    /// The shipping app is unprivileged, and the value step cannot be
    /// put back by an unprivileged caller, so neither strength may
    /// read as startable.
    func testAnUnprivilegedAppCannotStartEitherStrength() {
        for strength in ActivityFocus.Strength.allCases {
            guard case .unavailable = ActivityFocusLiveBackend.startAvailability(
                strength: strength, privileged: false
            ) else {
                return XCTFail("\(strength) must read unavailable to the unprivileged app")
            }
        }
    }

    /// The reason the interface shows is the backend's own refusal
    /// for the step that blocks the start — the same words the
    /// engine would refuse a candidate with.
    func testTheUnavailableReasonIsTheBackendsOwnRefusal() {
        guard case .unavailable(let reason) = ActivityFocusLiveBackend.startAvailability(
            strength: .mild, privileged: false
        ), case .notReversible(let refusal) = ActivityFocusLiveBackend.exactRestore(
            step: .nice, privileged: false
        ) else {
            return XCTFail("expected both derivations to refuse the unprivileged start")
        }
        XCTAssertEqual(reason, refusal)
    }

    /// Privilege repairs the value step but not the class step:  its
    /// baseline cannot be read for another process at any privilege,
    /// so Moderate still cannot start exactly-restorable.
    func testAPrivilegedAppCanStartMildButNotModerate() {
        XCTAssertEqual(
            ActivityFocusLiveBackend.startAvailability(strength: .mild, privileged: true),
            .available
        )
        guard case .unavailable = ActivityFocusLiveBackend.startAvailability(
            strength: .moderate, privileged: true
        ) else {
            return XCTFail("moderate must stay unavailable: the class step has no exact restore")
        }
    }
}
