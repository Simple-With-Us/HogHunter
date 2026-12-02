import AppKit
import Foundation
import SwiftUI

// MARK: - User choices

enum TimeWindow: String, CaseIterable, Identifiable {
    case now = "Now"
    case hour = "Past Hour"
    case day = "Past 24 Hours"

    var id: String { rawValue }

    var lookback: TimeInterval? {
        switch self {
        case .now: return nil
        case .hour: return 60 * 60
        case .day: return 24 * 60 * 60
        }
    }
}

enum HogSort: String, CaseIterable, Identifiable {
    case cpu = "CPU"
    case memory = "Memory"

    var id: String { rawValue }
}

enum HogGrouping: String, CaseIterable, Identifiable {
    case apps = "Apps"
    case processes = "Processes"

    var id: String { rawValue }
}

/// How per-process CPU is shown.  `perCore` is Activity Monitor's scale where
/// 100% is one core fully busy.  `machineShare` divides by the core count so a
/// row and the header share one 0-100 scale.
enum CpuScale: String, CaseIterable, Identifiable {
    case perCore = "Per Core"
    case machineShare = "Share of Machine"

    var id: String { rawValue }

    /// What the settings picker shows, which is not always the stored name:
    /// the machine-wide scale carries the core count it divides by, and
    /// "10 cores" is the whole point of picking it.  `machineShare` keeps its
    /// original raw value because that string is already in every user's
    /// defaults -- rewriting it would silently reset the setting.
    func displayLabel(coreCount: Int) -> String {
        switch self {
        case .perCore: return "Per Core"
        case .machineShare: return "Per Machine (\(max(1, coreCount)) Cores)"
        }
    }

    /// What the Settings picker shows, the same words the iPhone's CPU Scale
    /// picker uses.  No core count: the scale now covers server rows too,
    /// which divide by the server's cores, so one count would be wrong for
    /// half the rows.  The explanation under the picker gives both.
    var pickerLabel: String {
        switch self {
        case .perCore: return "Per Core"
        case .machineShare: return "Per Machine"
        }
    }

    /// The sentence under the Settings picker, right for Mac and server rows
    /// alike: each row divides by its own machine's cores.  The server's
    /// count is left out while it is unknown, and then server rows stay per
    /// core, which the sentence says when a server is set up.
    static func explanation(_ scale: CpuScale, macCores: Int, serverCores: Int?, hasServer: Bool) -> String {
        let mac = max(1, macCores)
        let counts = serverCores.map { "this Mac: \(HogFormat.coreCount(mac)), server: \(HogFormat.coreCount($0))" }
            ?? "this Mac: \(HogFormat.coreCount(mac))"
        let unknownServer = hasServer && serverCores == nil
            ? "\u{00A0} Server rows stay per core until the server reports its core count." : ""
        switch scale {
        case .perCore:
            return "Per Core matches Activity Monitor: 100% is one core fully busy, so one row can read more than 100% (\(counts))."
        case .machineShare:
            return "Per Machine divides each row by its own machine’s cores, so 100% means that whole machine (\(counts))." + unknownServer
        }
    }
}

enum MenuBarLabelMode: String, CaseIterable, Identifiable {
    case historyBars = "History Bars & %"
    case machinePercent = "Machine CPU"
    case topHogName = "Top Hog"
    case sparkline = "Live Sparkline"

    var id: String { rawValue }

    /// The order the Settings picker lists the modes in: the two charts
    /// first, as in the CPU History Chart picker.  allCases keeps its order,
    /// because the companion settings route matches against it.
    static let pickerOrder: [MenuBarLabelMode] = [.historyBars, .sparkline, .machinePercent, .topHogName]

    /// What Settings shows, the same words the iPhone's Menu Bar Shows
    /// picker uses (`CompanionSettingsLimits.menuBarLabelModeTitle`).  The
    /// raw values are stored and sent to the iPhone, so they never change;
    /// only this label does.
    var displayLabel: String {
        CompanionSettingsLimits.menuBarLabelModeTitle(rawValue)
    }
}

enum AppearanceChoice: String, CaseIterable, Identifiable {
    case light = "Light"
    case system = "System"
    case dark = "Dark"

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }

    /// The appearance the Mac is actually showing:  "Light" or "Dark", never
    /// "System".
    ///
    /// The phone's System choice follows the Mac, and the phone cannot see
    /// the Mac's screen, so it needs the resolved name.
    var resolvedName: String {
        switch self {
        case .light: return "Light"
        case .dark: return "Dark"
        case .system:
            let match = NSApp?.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua])
            return match == .darkAqua ? "Dark" : "Light"
        }
    }
}

// MARK: - Sampling types

/// A process identity that survives pid reuse.  `startTime` is
/// `ri_proc_start_abstime`; 0 when the kernel did not report one.
struct ProcessKey: Hashable, Codable {
    let pid: pid_t
    let startTime: UInt64

    var isKernelTask: Bool { pid == 0 }
}

/// One process as the sampler saw it.  Cheap fields only: no AppKit, no icons.
struct ProcessSample: Identifiable {
    var id: ProcessKey { key }
    let key: ProcessKey
    let ppid: pid_t
    let uid: uid_t
    /// `proc_name`, or the executable's last path component when the name is
    /// at the 31-character truncation limit.
    let name: String
    /// `proc_pidpath`, or "" when unavailable.
    let path: String
    /// Activity Monitor's scale: 100% is one core fully busy.  0 until a
    /// baseline exists for this key.
    let cpuPercent: Double
    let hasBaseline: Bool
    /// `ri_phys_footprint`, Activity Monitor's Memory column.  Falls back to
    /// `residentBytes` when rusage is unavailable.
    let footprintBytes: UInt64
    let residentBytes: UInt64
    let threadCount: Int
    let diskReadBytesPerSec: Double
    let diskWriteBytesPerSec: Double
    let idleWakeupsPerSec: Double
    var isSleepBlocker: Bool = false
    var isTamed: Bool = false
    var isKernelTask: Bool { key.isKernelTask }
}

enum MemoryPressure: Int, Equatable {
    case unknown = 0
    case normal = 1
    case warning = 2
    case critical = 4

    var label: String {
        switch self {
        case .unknown: return "unknown"
        case .normal: return "normal"
        case .warning: return "warning"
        case .critical: return "critical"
        }
    }

    /// Title Case, for anything shown inside a pill or other labelled chrome.
    /// `label` stays lowercase because it is spoken, not read.
    var displayLabel: String {
        switch self {
        case .unknown: return "Unknown"
        case .normal: return "Normal"
        case .warning: return "Warning"
        case .critical: return "Critical"
        }
    }
}

struct MachinePulse: Equatable {
    /// 0-100 across all cores, from host_statistics tick deltas.
    var cpuPercent: Double
    var coreCount: Int
    /// Sum of readable per-core CPU divided by `coreCount`, 0-100.
    var visibleCpuPercent: Double
    var readableProcessCount: Int
    /// Processes whose task info is denied (other users, root).
    var unreadableProcessCount: Int
    /// Activity Monitor's "Memory Used": app memory + wired + compressed.
    var memoryUsedBytes: UInt64
    var appMemoryBytes: UInt64
    var wiredBytes: UInt64
    var compressedBytes: UInt64
    var cachedFilesBytes: UInt64
    var totalMemoryBytes: UInt64
    var swapUsedBytes: UInt64
    var swapTotalBytes: UInt64
    var swapInBytesPerSec: Double
    var swapOutBytesPerSec: Double
    var pressure: MemoryPressure
    var thermalState: ProcessInfo.ThermalState
    var batteryPercent: Int? = nil
    var isCharging: Bool? = nil
    var powerSource: String? = nil
    var sampledAt: Date

    static let empty = MachinePulse(
        cpuPercent: 0, coreCount: max(1, ProcessInfo.processInfo.activeProcessorCount), visibleCpuPercent: 0,
        readableProcessCount: 0, unreadableProcessCount: 0,
        memoryUsedBytes: 0, appMemoryBytes: 0, wiredBytes: 0, compressedBytes: 0, cachedFilesBytes: 0,
        totalMemoryBytes: ProcessInfo.processInfo.physicalMemory,
        swapUsedBytes: 0, swapTotalBytes: 0, swapInBytesPerSec: 0, swapOutBytesPerSec: 0,
        pressure: .unknown, thermalState: .nominal,
        batteryPercent: nil, isCharging: nil, powerSource: nil,
        sampledAt: .distantPast
    )

    var memoryPercent: Double {
        guard totalMemoryBytes > 0 else { return 0 }
        return Double(memoryUsedBytes) / Double(totalMemoryBytes) * 100
    }

    /// Machine CPU not attributable to any readable process, 0-100.
    var invisibleCpuPercent: Double { max(0, cpuPercent - visibleCpuPercent) }
}

/// Result of one sampler pass.
struct Snapshot {
    var pulse: MachinePulse
    var processes: [ProcessSample]
    /// False on the first pass, when no process has a CPU baseline yet.
    var hasBaseline: Bool
}

// MARK: - Rows

struct HogRow: Identifiable, Hashable {
    /// "a-<groupKey>" for app groups, "p-<pid>-<start>" for processes,
    /// "h-<key>" for history rows.
    var id: String
    /// Live members; empty for history rows.
    var keys: [ProcessKey]
    var name: String
    var detail: String
    /// Per-core scale, before any `CpuScale` conversion for display.
    var cpuPercent: Double
    /// Footprint, summed across group members.
    var memoryBytes: UInt64
    /// History only.
    var peakMemoryBytes: UInt64?
    /// History only: fraction (0-1) of window samples in which the key appeared.
    var presence: Double?
    var icon: NSImage?
    var path: String?
    var isApp: Bool
    var isGroup: Bool
    var canQuit: Bool
    /// Why Quit is unavailable: "system process", "owned by another user", "this app".
    var quitBlockReason: String?
    var isTamed: Bool = false
    var isSleepBlocker: Bool = false
    var canTame: Bool = false

    var pid: pid_t? { keys.first?.pid }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    /// Every stored property except `icon`, which is an `NSImage` reference
    /// that is stable per bundle and would only ever compare by identity.
    static func == (lhs: HogRow, rhs: HogRow) -> Bool {
        lhs.id == rhs.id
            && lhs.cpuPercent == rhs.cpuPercent
            && lhs.memoryBytes == rhs.memoryBytes
            && lhs.keys == rhs.keys
            && lhs.name == rhs.name
            && lhs.detail == rhs.detail
            && lhs.path == rhs.path
            && lhs.isApp == rhs.isApp
            && lhs.isGroup == rhs.isGroup
            && lhs.peakMemoryBytes == rhs.peakMemoryBytes
            && lhs.presence == rhs.presence
            && lhs.canQuit == rhs.canQuit
            && lhs.quitBlockReason == rhs.quitBlockReason
            && lhs.isTamed == rhs.isTamed
            && lhs.isSleepBlocker == rhs.isSleepBlocker
            && lhs.canTame == rhs.canTame
    }
}

// MARK: - Severity

enum Severity: Equatable {
    case calm
    case elevated
    case hot

    /// Header CPU on the 0-100 all-cores scale.
    static func forMachineCpu(_ percent: Double) -> Severity {
        if percent >= 85 { return .hot }
        if percent >= 60 { return .elevated }
        return .calm
    }

    /// Row CPU on whatever scale the value is already on.  The per-core scale
    /// is calibrated against the original Activity Monitor thresholds
    /// (300% = 3 cores busy, 100% = 1 core busy); `machineShare` divides the
    /// per-core thresholds by `coreCount` so the colour tracks the value the
    /// user is actually looking at.
    static func forProcessCpu(_ percent: Double, scale: CpuScale = .perCore, coreCount: Int = 1) -> Severity {
        let perCore: Double
        switch scale {
        case .perCore: perCore = percent
        case .machineShare: perCore = percent * Double(max(1, coreCount))
        }
        if perCore >= 300 { return .hot }
        if perCore >= 100 { return .elevated }
        return .calm
    }

    static func forPressure(_ pressure: MemoryPressure) -> Severity {
        switch pressure {
        case .critical: return .hot
        case .warning: return .elevated
        case .normal, .unknown: return .calm
        }
    }

    /// Disk, on the fraction-spent scale.  A full volume is the only disk
    /// problem there is, so the bar only turns colour when it is genuinely
    /// getting tight rather than at some arbitrary half-way mark.
    static func forDisk(_ usedFraction: Double) -> Severity {
        if usedFraction >= 0.9 { return .hot }
        if usedFraction >= 0.75 { return .elevated }
        return .calm
    }

    var color: Color {
        switch self {
        case .calm: return Color(red: 0.18, green: 0.42, blue: 0.78)
        case .elevated: return Color(red: 0.80, green: 0.52, blue: 0.10)
        case .hot: return Color(red: 0.75, green: 0.18, blue: 0.16)
        }
    }
}

/// Free space on the boot volume, read straight from the filesystem -- no
/// scan, so it is cheap enough to sit in the panel.
///
/// `volumeAvailableCapacityForImportantUsage` is the number that matters on
/// APFS: it counts purgeable space the volume can hand back on demand, where
/// `volumeAvailableCapacity` does not and makes a healthy disk look full.
struct DiskSpace: Equatable {
    var freeBytes: UInt64
    var totalBytes: UInt64

    /// 0-1 of the volume that is spoken for.
    var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return max(0, min(1, 1 - Double(freeBytes) / Double(totalBytes)))
    }

    /// Nil when the volume cannot be read at all, which the panel must not
    /// confuse with an empty disk.
    static func current() -> DiskSpace? {
        guard let values = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(
            forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey]
        ), let total = values.volumeTotalCapacity, total > 0,
        // A capacity the volume will not report is an unmeasured disk, not
        // an empty one:  the reclaim paths gate permanent deletes on this
        // number, and nil is how "not measured" travels.
        let free = values.volumeAvailableCapacityForImportantUsage else { return nil }
        return DiskSpace(freeBytes: UInt64(max(0, free)), totalBytes: UInt64(total))
    }
}

// MARK: - Formatting

/// Number formatting for the panel.
///
/// These helpers deliberately call `String(format:)` with no locale.  A
/// non-nil locale makes CoreFoundation build an ICU number formatter (and
/// load locale resources) for `%f` / `%d` on every call, which hung the
/// main thread when every row reformatted on every refresh tick
/// (HOGHUNTER-G).  With no locale, formatting takes the non-localized C
/// path: it always prints `.` as the decimal separator and never touches
/// ICU, which is exactly the output these helpers want (`12.3%`,
/// `1.4 GB`, `512 MB`).  Do not pass a locale here again.
enum HogFormat {
    /// One decimal below 100, an integer at or above.  Always a "%" suffix.
    static func cpu(_ value: Double) -> String {
        let v = value.isFinite ? max(0, value) : 0
        if v < 100 { return String(format: "%.1f%%", v) }
        return String(format: "%.0f%%", v)
    }

    /// Converts a per-core value for display under the chosen scale.
    static func cpu(_ perCore: Double, scale: CpuScale, coreCount: Int) -> String {
        switch scale {
        case .perCore: return cpu(perCore)
        case .machineShare: return cpu(perCore / Double(max(1, coreCount)))
        }
    }

    // MARK: Server CPU

    /// The scale a server CPU number is actually shown on.  Per Machine
    /// divides by the server's own core count, never the Mac's, so with the
    /// server's cores unknown (nil or 0) the number stays per core rather
    /// than being called a machine share it is not.  The number, its
    /// caption, its spoken label and its help all read this one answer, so
    /// no label can disagree with the number beside it.
    static func serverCpuScale(_ scale: CpuScale, cores: Int?) -> CpuScale {
        guard scale == .machineShare, let cores, cores > 0 else { return .perCore }
        return .machineShare
    }

    /// A server CPU reading, which the collector reports as percent of one
    /// core, on the chosen scale.  Per Core keeps the whole percents the
    /// server rows have always shown ("489%"); Per Machine divides by the
    /// server's cores and formats like the Mac rows do ("30.6%").  Nil for a
    /// missing, non-finite or negative reading, so the row keeps its dash.
    static func serverCpu(_ perCore: Double?, scale: CpuScale, cores: Int?) -> String? {
        guard let perCore, perCore.isFinite, perCore >= 0 else { return nil }
        guard serverCpuScale(scale, cores: cores) == .machineShare, let cores else {
            return String(format: "%.0f%%", perCore)
        }
        return cpu(perCore / Double(cores))
    }

    /// The caption over a list of server CPU numbers.
    static func serverCpuCaption(scale: CpuScale, cores: Int?) -> String {
        guard serverCpuScale(scale, cores: cores) == .machineShare, let cores else { return "CPU per core" }
        return "CPU share of \(coreCount(cores))"
    }

    /// What VoiceOver says for a server CPU number already formatted by
    /// `serverCpu`.  The per-core wording is the one the rows have always
    /// spoken.
    static func serverCpuSpoken(_ shown: String, scale: CpuScale, cores: Int?) -> String {
        guard serverCpuScale(scale, cores: cores) == .machineShare, let cores else { return "\(shown) of one CPU core" }
        return "\(shown) of the server’s \(coreCount(cores))"
    }

    /// The help line on a server CPU number.  It always gives the reading as
    /// cores too, so a number over 100% never has to be decoded: "489% of
    /// one core: about 4.9 of 16 cores, capped at 6".  The cap is a Coolify
    /// workload's CPU limit, when it has one.
    static func serverCpuHelp(_ perCore: Double?, scale: CpuScale, cores: Int?, limitCores: Double? = nil) -> String? {
        guard let perCore, let shown = serverCpu(perCore, scale: scale, cores: cores) else { return nil }
        // Below 0.05 cores the reading says "under 0.1" rather than a
        // two-decimal figure for a near-idle row; from 0.05 to 0.1 it gives
        // two decimals ("about 0.07"), and from there one ("about 4.9").
        let busy = perCore < 5 ? "under 0.1" : "about \(coreAmount(perCore / 100))"
        let lead = serverCpuScale(scale, cores: cores) == .machineShare ? "\(shown) of the server" : "\(shown) of one core"
        var detail: String
        if let cores, cores > 0 {
            detail = "\(busy) of \(coreCount(cores))"
        } else {
            detail = "\(busy) \(busy == "about 1" ? "core" : "cores") busy"
        }
        if let limitCores, limitCores.isFinite, limitCores > 0 {
            detail += ", capped at \(coreAmount(limitCores))"
        }
        return "\(lead): \(detail)"
    }

    /// A count of cores to one decimal, without a trailing ".0": "4.9", "6".
    /// Below 0.1 it keeps two decimals with trailing zeros trimmed ("0.02",
    /// "0.05"), so a tiny workload cap never prints as "0".
    static func coreAmount(_ cores: Double) -> String {
        let value = cores.isFinite ? max(0, cores) : 0
        if value > 0, value < 0.1 {
            var text = String(format: "%.2f", value)
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
            return text
        }
        let text = String(format: "%.1f", value)
        return text.hasSuffix(".0") ? String(text.dropLast(2)) : text
    }

    /// A whole number of cores with its noun: "1 core", "16 cores".
    static func coreCount(_ count: Int) -> String {
        count == 1 ? "1 core" : "\(count) cores"
    }

    /// The help on a workload's At Cap chip: "Using about 0.9 of the 1 core
    /// its limit allows."  The noun follows the formatted cap, so a cap that
    /// prints as "1" reads "core".
    static func atCapDetail(cpuPercent: Double?, limitCores: Double?) -> String {
        let used = cpuPercent.map { coreAmount($0 / 100) } ?? "—"
        let cap = limitCores.map(coreAmount) ?? "—"
        return "Using about \(used) of the \(cap) \(cap == "1" ? "core" : "cores") its limit allows."
    }

    /// Binary units labeled GB and MB, like Activity Monitor.  Integer MB
    /// below 1 GB, one decimal GB above.  The unit is chosen against the value
    /// the next unit down would round to, so "1024 MB" and "1024 KB" -- which
    /// are just the next unit up -- can never be printed.
    static func memory(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824
        let mb = Double(bytes) / 1_048_576
        let kb = Double(bytes) / 1024
        if mb >= 1023.5 { return String(format: "%.1f GB", gb) }
        if kb >= 1023.5 { return String(format: "%.0f MB", mb) }
        return String(format: "%.0f KB", kb)
    }

    /// The display bucket `memory(_:)` puts a byte count in, as one integer:
    /// two counts share a bucket exactly when they format to the same
    /// string.  The branch and the printed number are both recovered
    /// arithmetically (printf rounds half to even, which is what
    /// `rounded(.toNearestOrEven)` does), so a caller that only needs to
    /// know whether two counts print alike never pays for a
    /// `String(format:)`.  The sort comparators in `HogStore` ask that
    /// question on every comparison, over the whole process list, on
    /// every refresh tick, which was part of the HOGHUNTER-G hang shape.
    static func memoryBucket(_ bytes: UInt64) -> Int64 {
        let gb = Double(bytes) / 1_073_741_824
        let mb = Double(bytes) / 1_048_576
        let kb = Double(bytes) / 1024
        if mb >= 1023.5 { return 2_000_000_000 + Int64((gb * 10).rounded(.toNearestOrEven)) }
        if kb >= 1023.5 { return 1_000_000_000 + Int64(mb.rounded(.toNearestOrEven)) }
        return Int64(kb.rounded(.toNearestOrEven))
    }

    /// "12 MB/s", "1.4 GB/s", "0 KB/s".
    static func rate(_ bytesPerSecond: Double) -> String {
        guard bytesPerSecond.isFinite, bytesPerSecond > 0 else { return "0 KB/s" }
        return memory(UInt64(bytesPerSecond)) + "/s"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(max(0, seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        if h > 0 { return "\(h)h \(m)m" }
        if m > 0 { return "\(m) min" }
        return "\(total) s"
    }

    /// How full a volume is and how much room is left, said the same way for
    /// every volume: the internal disk, an external drive, a Time Machine
    /// destination.  The internal disk used to read "17.0 of 460.4 GB free"
    /// while the others read "69% used · 145.4 GB free", which read as two
    /// different facts about two different things.
    static func capacity(usedPercent: Double?, freeBytes: UInt64?) -> String {
        guard let usedPercent, let freeBytes else { return "Unavailable" }
        return "\(Int(usedPercent.rounded()))% used · \(memory(freeBytes)) free"
    }

    static func percent(_ fraction: Double) -> String {
        String(format: "%.0f%%", max(0, min(1, fraction)) * 100)
    }

    /// "1,115" -- a process count is unreadable at four digits without a
    /// separator.  Hand-rolled rather than `NumberFormatter` so the separator
    /// stays a comma in every locale, like every other number here.
    static func count(_ value: Int) -> String {
        let digits = String(value)
        guard digits.count > 3 else { return digits }
        var grouped = ""
        for (offset, character) in digits.reversed().enumerated() {
            if offset > 0, offset % 3 == 0 { grouped.append(",") }
            grouped.append(character)
        }
        return String(grouped.reversed())
    }
}
