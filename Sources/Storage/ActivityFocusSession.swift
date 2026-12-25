import Combine
import Foundation

/// The owner's Focus settings, and the session that runs one Prioritize.
///
/// The engine (ActivityFocus) holds the rules and the journal.  This file
/// holds everything around it that is not a rule:  the settings the owner
/// picks, the one running session, its optional time limit, and its
/// reminders.  Time and timers are injected, the same way the engine
/// injects its system seams, so a test drives the whole session with a
/// fake clock and nothing here reaches a real timer or a real process.
///
/// The settings are independent on purpose.  Tame strength, Prioritize
/// strength, duration and reminders are four separate stored values, and
/// changing one never changes another.  A strength is read at the moment
/// an action is taken, so changing a strength never reapplies anything to
/// a process that is already changed:  a running session keeps the
/// strength it started with, and a process already slowed by Tame keeps
/// the change it was given until it is restored.
struct ActivityFocusSettings: Equatable {
    /// How far Tame lowers a process.  The current Tame behavior is the
    /// default, so a fresh install tames exactly as it always has.
    var tameStrength: ProcessControl.TameStrength = .strong
    /// How far Prioritize lowers eligible competitors.  Mild is the
    /// engine's default.
    var prioritizeStrength: ActivityFocus.Strength = .mild
    /// How long a Prioritize session may run, in minutes.  Nil is No
    /// Limit:  the session runs until it is stopped.
    var durationMinutes: Int? = nil
    /// Whether the running session offers its review reminders.
    var remindersEnabled: Bool = true
    /// Minutes between reminders.  Thirty is a suggested starting point
    /// the owner can change, not a value anybody picked for them.
    var reminderIntervalMinutes: Int = 30

    /// The stored settings, read from the same defaults the Settings
    /// window writes through `@AppStorage`.
    static func load(from defaults: UserDefaults) -> ActivityFocusSettings {
        var settings = ActivityFocusSettings()
        if let raw = defaults.string(forKey: HogStore.Key.focusTameStrength),
           let value = ProcessControl.TameStrength(rawValue: raw) {
            settings.tameStrength = value
        }
        if let raw = defaults.string(forKey: HogStore.Key.focusPrioritizeStrength),
           let value = ActivityFocus.Strength(rawValue: raw) {
            settings.prioritizeStrength = value
        }
        if defaults.object(forKey: HogStore.Key.focusDurationMinutes) != nil {
            let minutes = defaults.integer(forKey: HogStore.Key.focusDurationMinutes)
            settings.durationMinutes = minutes > 0 ? minutes : nil
        }
        if defaults.object(forKey: HogStore.Key.focusRemindersEnabled) != nil {
            settings.remindersEnabled = defaults.bool(forKey: HogStore.Key.focusRemindersEnabled)
        }
        let interval = defaults.integer(forKey: HogStore.Key.focusReminderIntervalMinutes)
        if interval > 0 {
            settings.reminderIntervalMinutes = interval
        }
        return settings
    }

    /// Writes every value under its own key, so one setting's write can
    /// never carry another setting along with it.
    func save(to defaults: UserDefaults) {
        defaults.set(tameStrength.rawValue, forKey: HogStore.Key.focusTameStrength)
        defaults.set(prioritizeStrength.rawValue, forKey: HogStore.Key.focusPrioritizeStrength)
        defaults.set(durationMinutes ?? 0, forKey: HogStore.Key.focusDurationMinutes)
        defaults.set(remindersEnabled, forKey: HogStore.Key.focusRemindersEnabled)
        defaults.set(reminderIntervalMinutes, forKey: HogStore.Key.focusReminderIntervalMinutes)
    }
}

extension ActivityFocus.Strength {
    /// The plain-English lead for a Prioritize strength:  whose priority
    /// changes, and which way.  The chosen app's priority never changes;
    /// the eligible competitors are the ones that are lowered.
    var lead: String {
        switch self {
        case .mild:
            return "Mild Prioritize:  The chosen app keeps its priority.\u{00A0} Eligible competing processes are lowered a little so the chosen app gets CPU time first."
        case .moderate:
            return "Moderate Prioritize:  The chosen app keeps its priority.\u{00A0} Eligible competing processes are lowered more so the chosen app gets CPU time first."
        }
    }

    /// The technical line under the lead, taken from the engine's own
    /// parameters:  Mild raises each eligible competitor's scheduling
    /// value by 5; Moderate raises it by 10 and adds the background
    /// scheduling step, which the engine writes only where the step's
    /// current state could be read and can be put back exactly.
    var technicalDetail: String {
        switch self {
        case .mild:
            return "CPU scheduling adjustment for each eligible competitor: +5 (lower priority)."
        case .moderate:
            return "CPU scheduling adjustment for each eligible competitor: +10 (lower priority) · macOS background scheduling, when that change can be read back and undone exactly."
        }
    }
}

/// One running Prioritize session.
///
/// A session is the engine's apply, plus the life around it:  the time
/// limit that ends it, the reminders that offer a review, and the stop
/// that puts everything back.  Ending, expiry, the target exiting and the
/// app quitting all end the same way, through the engine's restore, which
/// puts back only this session's exact changes and refuses a value
/// somebody else changed — and the refusal is reported, never hidden.
///
/// Reminders never apply a change.  A reminder only says the session is
/// still running and offers the choice to keep it or stop it.  While one
/// reminder is showing, no second one is scheduled, and the next one is
/// counted from when the owner answers, so a Mac that slept through
/// several intervals wakes to one reminder, not a backlog.
final class ActivityFocusSession: ObservableObject {
    /// Time and timers, injected so a test drives the session with a
    /// fake clock.
    struct Clock {
        var now: () -> Date
        /// Schedules one firing after the delay.  The closure it returns
        /// cancels that firing.
        var schedule: (TimeInterval, @escaping () -> Void) -> () -> Void
    }

    /// One process the session changed, with what was done to it.
    struct Affected: Equatable {
        var name: String
        var summary: String
    }

    /// The running session, as the interface shows it.
    struct Active: Equatable {
        var target: ActivityFocus.Identity
        var targetName: String
        /// The strength the session started with.  A settings change
        /// during the session does not change this.
        var strength: ActivityFocus.Strength
        var settings: ActivityFocusSettings
        var startedAt: Date
        /// When the session ends on its own, or nil for No Limit.
        var expiresAt: Date?
        var affected: [Affected]
    }

    private let controller: ActivityFocus.Controller
    private let clock: Clock

    @Published private(set) var active: Active?
    /// True while a reminder is on screen waiting for an answer.
    @Published private(set) var reminderPending = false
    /// How many reminders this session has shown.
    @Published private(set) var remindersShown = 0
    /// The outcomes of the last start, stop or recovery, for the report
    /// the interface shows.  A refused restore is here, in plain words.
    @Published private(set) var lastOutcomes: [ActivityFocus.Outcome] = []
    /// Why the session ended on its own — the time limit was reached, or
    /// the target exited — or nil when the owner stopped it.
    @Published private(set) var endNote: String?

    private var cancelExpiry: (() -> Void)?
    private var cancelReminder: (() -> Void)?

    init(controller: ActivityFocus.Controller, clock: Clock) {
        self.controller = controller
        self.clock = clock
    }

    var isActive: Bool { active != nil }

    /// What Focus did to one changed process, in the owner's terms:  the
    /// scheduling adjustment it applied, and the background scheduling
    /// step when that landed too.
    static func summary(of change: ActivityFocus.Change) -> String {
        var parts: [String] = []
        if let before = change.baseline.nice, let after = change.applied.nice, after != before {
            parts.append("CPU scheduling adjustment: +\(after - before) (lower priority)")
        }
        if change.baseline.darwinBackground == false, change.applied.darwinBackground == true {
            parts.append("macOS background scheduling")
        }
        return parts.isEmpty ? "changed" : parts.joined(separator: " · ")
    }

    /// Starts a session for one target over the given candidates.
    ///
    /// Only one session runs at a time:  a start while one is running is
    /// refused and changes nothing.  A start that lowers nothing — every
    /// candidate excluded, unreadable or impossible to put back — leaves
    /// no session running, and the outcomes say why for each candidate.
    @discardableResult
    func start(
        target: ActivityFocus.Identity,
        targetName: String,
        candidates: [ActivityFocus.Candidate],
        settings: ActivityFocusSettings
    ) -> [ActivityFocus.Outcome] {
        if let active {
            let outcomes: [ActivityFocus.Outcome] = [
                .skipped("Focus is already prioritizing \(active.targetName), so nothing was changed.  Stop it before prioritizing another app.")
            ]
            lastOutcomes = outcomes
            return outcomes
        }
        let outcomes = controller.apply(
            target: target, strength: settings.prioritizeStrength, candidates: candidates
        )
        lastOutcomes = outcomes
        let affected = outcomes.compactMap { outcome -> Affected? in
            guard case .applied(let change, _) = outcome else { return nil }
            return Affected(name: change.name, summary: Self.summary(of: change))
        }
        guard !affected.isEmpty else { return outcomes }
        let started = clock.now()
        active = Active(
            target: target,
            targetName: targetName,
            strength: settings.prioritizeStrength,
            settings: settings,
            startedAt: started,
            expiresAt: settings.durationMinutes.map {
                started.addingTimeInterval(TimeInterval($0 * 60))
            },
            affected: affected
        )
        endNote = nil
        scheduleTimers()
        return outcomes
    }

    /// Stops the session and puts back only what it changed.
    ///
    /// The outcomes are the report:  a process whose value somebody else
    /// changed is left alone and its outcome says so, in the open.
    @discardableResult
    func stop() -> [ActivityFocus.Outcome] {
        cancelTimers()
        reminderPending = false
        guard active != nil else {
            lastOutcomes = []
            return []
        }
        active = nil
        let outcomes = controller.restoreAll()
        lastOutcomes = outcomes
        return outcomes
    }

    /// The owner answered the reminder by keeping the session running.
    /// The next reminder is counted from now, so time spent with the
    /// reminder on screen — or asleep — never stacks reminders up.
    func keepPrioritizing() {
        guard active != nil, reminderPending else { return }
        reminderPending = false
        scheduleReminder()
    }

    /// Ends the session from the reminder.  The reminder itself changed
    /// nothing; this is the owner's own stop, through the same restore
    /// as any other.
    @discardableResult
    func stopFromReminder() -> [ActivityFocus.Outcome] {
        stop()
    }

    /// Called as the process table is refreshed:  a target that has
    /// exited ends the session, and what was lowered for it is put back.
    func checkTarget() {
        guard let active else { return }
        if case .gone = controller.seams.read(active.target) {
            endNote = "\(active.targetName) has exited, so Prioritize ended."
            _ = stop()
        }
    }

    /// Reconciles the journal after a restart, and resumes nothing.
    ///
    /// A change the previous run left behind is put back when the live
    /// state still proves it is Focus's own work, and is left alone and
    /// reported when it does not.  The session itself never resumes:  a
    /// new Prioritize is always a fresh choice.
    @discardableResult
    func recoverOnLaunch() -> [ActivityFocus.Outcome] {
        let outcomes = controller.recover()
        lastOutcomes = outcomes
        return outcomes
    }

    /// Clears the end note and the last report once the owner has seen
    /// them.
    func acknowledgeReport() {
        endNote = nil
        lastOutcomes = []
    }

    // MARK: - Timers

    private func scheduleTimers() {
        cancelTimers()
        guard let active else { return }
        if let expiresAt = active.expiresAt {
            let delay = max(0, expiresAt.timeIntervalSince(clock.now()))
            cancelExpiry = clock.schedule(delay) { [weak self] in
                guard let self, self.active != nil else { return }
                self.endNote = "The time limit was reached, so Prioritize ended."
                _ = self.stop()
            }
        }
        scheduleReminder()
    }

    private func scheduleReminder() {
        guard let active, active.settings.remindersEnabled, !reminderPending else { return }
        let delay = TimeInterval(active.settings.reminderIntervalMinutes * 60)
        cancelReminder = clock.schedule(delay) { [weak self] in
            guard let self, self.active != nil, !self.reminderPending else { return }
            // A reminder changes nothing.  It only marks that one is
            // waiting for the owner's answer, and no second reminder is
            // scheduled behind it.
            self.reminderPending = true
            self.remindersShown += 1
            self.cancelReminder = nil
        }
    }

    private func cancelTimers() {
        cancelExpiry?()
        cancelExpiry = nil
        cancelReminder?()
        cancelReminder = nil
    }
}
