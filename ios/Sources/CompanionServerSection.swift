import Foundation

/// The iPhone Server tab has focused panes, like the Mac dashboard.  Both
/// hosts belong on the app's top-level Overview, not in a nested Server pane.
///
/// Foundation only, so the Mac test bundle can pin which rows each section
/// shows.
enum CompanionServerSection: String, CaseIterable, Identifiable {
    case overview = "Overview" // Legacy storage and screenshot frames only.
    case activity = "Activity"
    case storage = "Storage"
    case maintenance = "Maintenance"

    var id: String { rawValue }

    static let interactiveCases: [Self] = [.activity, .storage, .maintenance]

    static func visibleSections(for screenshot: Self?) -> [Self] {
        screenshot == .overview ? [.overview] + interactiveCases : interactiveCases
    }

    /// CPU, memory and swap, and the paging readings beside them.
    var showsActivityReadings: Bool { self == .overview || self == .activity }
    /// The server's own processes.
    var showsProcesses: Bool { self == .overview || self == .activity }
    /// The Coolify workloads the server runs.
    var showsWorkloads: Bool { self == .overview || self == .activity }
    /// Disks, app databases, directories and the container storage readings.
    var showsStorageReadings: Bool { self == .overview || self == .storage }
    /// The tool states: the maintenance work the server runs.
    var showsTools: Bool { self == .overview || self == .maintenance }
    /// The Mac maintenance switch and server cleanup policy.
    var showsMaintenanceControls: Bool { self == .overview || self == .maintenance }

    /// The screenshot lane's flags.  A flag picks the section whatever the
    /// phone last remembered, so a capture does not depend on stored state.
    static func screenshotOverride(arguments: [String]) -> CompanionServerSection? {
        // The Details and Controls frames are slices of the Overview, so they
        // win over a stored section as well.
        if arguments.contains("-HogHunterServerDetails") || arguments.contains("-HogHunterServerControls") { return .overview }
        if arguments.contains("-HogHunterServerActivity") { return .activity }
        if arguments.contains("-HogHunterServerStorage") { return .storage }
        if arguments.contains("-HogHunterServerMaintenance") || arguments.contains("-HogHunterServerScan") { return .maintenance }
        // A bare server capture is the Overview, whatever an earlier run stored.
        if arguments.contains("-HogHunterServer") || arguments.contains("-HogHunterServerConfirm") { return .overview }
        return nil
    }

    /// The flags are read once: they cannot change while the app runs, and the
    /// view body would otherwise copy the process arguments on every update.
    static let screenshotSection = screenshotOverride(arguments: ProcessInfo.processInfo.arguments)

    /// The Scan frame captures the cleaner controls directly in the Server list.
    static let screenshotShowsCleaner = ProcessInfo.processInfo.arguments.contains("-HogHunterServerScan")

    /// Old installs saved Overview.  Open Activity without losing other choices.
    static func stored(_ raw: String) -> CompanionServerSection {
        guard let section = Self(rawValue: raw), interactiveCases.contains(section) else { return .activity }
        return section
    }
}
