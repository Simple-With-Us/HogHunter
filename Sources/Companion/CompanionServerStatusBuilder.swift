import CryptoKit
import Foundation

/// Turns what the Mac read from the server into the phone's server block.
///
/// Mac only: the phone sees the wire types in `CompanionSnapshot.swift`, never
/// the server's own models.  Two things happen here that the phone relies on.
/// A number the server did not give stays nil, so the phone draws a dash and
/// never a zero.  And every `Double` is checked for being finite, because one
/// NaN or infinity makes `JSONEncoder` refuse the whole snapshot, which would
/// freeze the phone on its last reading.
/// Holds the last server block, so a publish on every Mac sample does not
/// rebuild one from a reading that arrives once a minute.  The key holds all
/// the block depends on.  The reading state is part of it because that is the
/// one field that changes with the clock alone, and the fetch time covers the
/// history and growth figures, which change only when a fetch lands.
struct CompanionServerStatusMemo {
    struct Key: Equatable {
        let host: String
        let snapshot: VPSStatusSnapshot?
        let error: String?
        let fetchedAt: Date?
        let readingState: CompanionServerState
        /// The CPU Scale the rows' text was formatted on, so a change of
        /// scale rebuilds the block without waiting for the next fetch.
        var cpuScale: CpuScale = .perCore
        var maintenanceTargetID: UUID? = nil
    }

    private var last: (key: Key, status: CompanionServerStatus)?

    mutating func status(for key: Key, build: () -> CompanionServerStatus) -> CompanionServerStatus {
        if let last, last.key == key { return last.status }
        let status = build()
        last = (key, status)
        return status
    }
}

enum CompanionServerStatusBuilder {
    /// As many as the Mac's own card lists.
    static let processLimit = 12
    /// Enough for any real host, and a ceiling on what one poll carries.
    static let workloadLimit = 40
    static let directoryLimit = 20
    /// One line of a connection error is what the phone needs.
    static let errorTextLimit = 240

    static func make(
        configuredHost: String,
        snapshot: VPSStatusSnapshot?,
        error: String?,
        fetchedAt: Date?,
        cpuHistory: [Double],
        databaseChange: (String) -> Double?,
        directoryChange: (String) -> Double?,
        cpuScale: CpuScale = .perCore,
        maintenanceTargetID: UUID? = nil,
        now: Date = Date()
    ) -> CompanionServerStatus {
        let host = configuredHost.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return CompanionServerStatus(state: CompanionServerState.notConfigured.rawValue)
        }
        let errorText = oneLine(error)
        guard let snapshot else {
            let state: CompanionServerState = errorText == nil ? .noReading : .error
            return CompanionServerStatus(state: state.rawValue, fetchedAt: fetchedAt, errorText: errorText)
        }
        let generatedAt = snapshot.generatedAtDate
        let state: CompanionServerState = errorText != nil
            ? .error
            : CompanionServerStatus.readingState(generatedAt: generatedAt, now: now)
        let cpu = snapshot.cpu.map { self.cpu($0, history: cpuHistory) }
        let memory = snapshot.memory.flatMap(self.memory)
        let swap = snapshot.swap.flatMap(self.swap)
        let devices = self.devices(snapshot)
        let processes = snapshot.processes
        // The rows' CPU text follows the Mac's CPU Scale, divided by the
        // server's own cores; `cpuPercent` stays raw for the phone's sort.
        let serverCores = snapshot.cpu.flatMap { $0.cores > 0 ? $0.cores : nil }
        return CompanionServerStatus(
            state: state.rawValue,
            host: snapshot.host.isEmpty ? nil : snapshot.host,
            generatedAt: generatedAt,
            fetchedAt: fetchedAt,
            errorText: errorText,
            headline: headline(snapshot, cpu: cpu, memory: memory),
            cpu: cpu,
            memory: memory,
            swap: swap,
            pressure: snapshot.memoryPressure.map(pressure),
            devices: devices,
            databases: snapshot.appDbs.map { databases($0, change: databaseChange) },
            directories: snapshot.largestDirs.map { directories($0, change: directoryChange) },
            storageDiagnostics: snapshot.storageDiagnostics.map(diagnostics),
            tools: snapshot.toolStatuses?.map(tool),
            processes: processes.map { cpuShortlist($0).map { process($0, scale: cpuScale, cores: serverCores) } },
            memoryProcesses: processes.map { memoryShortlist($0).map { process($0, scale: cpuScale, cores: serverCores) } },
            processCount: processes?.count,
            workloads: snapshot.coolify?.prefix(workloadLimit).map { workload($0, scale: cpuScale, cores: serverCores) },
            maintenance: snapshot.maintenance.map(maintenance),
            maintenanceTargetID: maintenanceTargetID
        )
    }

    /// The server's maintenance record, bounded exactly like the server's
    /// own history so the phone and the Mac agree on what ended when.
    static func maintenance(_ value: VPSMaintenance) -> CompanionServerMaintenance {
        CompanionServerMaintenance(
            thresholdUsedPercent: value.thresholds?.usedPercentAtOrAbove,
            thresholdFreeBytes: value.thresholds?.freeBytesAtOrBelow,
            history: value.history?.prefix(CompanionServerMaintenance.historyLimit).map { run in
                CompanionServerMaintenanceRun(
                    finishedAt: run.finishedAtDate,
                    mode: run.mode,
                    status: run.status,
                    observedFreeDeltaBytes: run.observedFreeDeltaBytes,
                    fleetExtraObservedFreeDeltaBytes: run.fleetExtraObservedFreeDeltaBytes,
                    removedCount: run.removedCount,
                    candidateCount: run.candidateCount
                )
            }
        )
    }

    /// The authoritative CPU shortlist from the collector's full sampled
    /// rows (HH-255): strictly descending CPU, then the same `id`
    /// tie-break the Mac's own server ranking (`ServerProcessRank.sorted`)
    /// uses, so the phone and the Mac pick the same rows on a tie.
    static func cpuShortlist(_ processes: [VPSProcess]) -> [VPSProcess] {
        Array(processes.sorted { a, b in
            let aCpu = cpuReading(a), bCpu = cpuReading(b)
            if aCpu != bCpu { return aCpu > bCpu }
            return a.id < b.id
        }.prefix(processLimit))
    }

    /// The authoritative Memory shortlist from the same sampled rows:
    /// strictly descending Memory, then the same `id` tie-break as the
    /// CPU shortlist and the Mac's own server ranking.
    static func memoryShortlist(_ processes: [VPSProcess]) -> [VPSProcess] {
        Array(processes.sorted { a, b in
            let aMem = memoryReading(a), bMem = memoryReading(b)
            if aMem != bMem { return aMem > bMem }
            return a.id < b.id
        }.prefix(processLimit))
    }

    /// Every sampled row the phone is sent, CPU shortlist first: the union
    /// the server action routes resolve against, so a row on either list is
    /// actionable and a row on neither is not.
    static func advertisedProcesses(_ processes: [VPSProcess]) -> [VPSProcess] {
        var seen = Set<String>()
        return (cpuShortlist(processes) + memoryShortlist(processes)).filter { seen.insert($0.id).inserted }
    }

    private static func cpuReading(_ process: VPSProcess) -> Double {
        process.cpuPercent.isFinite && process.cpuPercent >= 0 ? process.cpuPercent : -1
    }

    private static func memoryReading(_ process: VPSProcess) -> Int64 {
        process.memoryBytes.flatMap { $0 >= 0 ? $0 : nil } ?? -1
    }

    /// Which issue buttons the phone may show: each is on only while the
    /// opt-in its action needs is on.  All off by default.
    struct IssueActionsAllowed: Equatable, Sendable {
        var quit = false
        var clean = false
        var refresh = false

        static let none = IssueActionsAllowed()
    }

    /// The Flagged Issues as the phone reads them.  The Mac's button travels as
    /// an action kind, and only when the phone may do it: Retry is the server
    /// refresh, Quit is the phone's own quit flow with its confirmation, and
    /// Clean opens the phone's Disk Cleaner.  Nothing here is a new route.
    static func issues(_ issues: [FlaggedIssue], allowed: IssueActionsAllowed = .none) -> [CompanionFlaggedIssue] {
        issues.map { issue in
            CompanionFlaggedIssue(
                id: issue.id,
                title: issue.title,
                message: issue.message,
                priority: issue.priority.rawValue,
                priorityText: issue.priority.shortLabel,
                host: issue.host == .server ? CompanionFlaggedIssue.serverHost : issue.host.rawValue,
                category: issue.category.rawValue,
                action: action(for: issue, allowed: allowed)?.rawValue
            )
        }
    }

    /// The phone's action for one issue, or nil.  Matched on the Mac's button
    /// title and the host, so a Mac button with no phone counterpart stays home.
    static func action(for issue: FlaggedIssue, allowed: IssueActionsAllowed) -> CompanionIssueAction? {
        switch (issue.actionTitle, issue.host) {
        case ("Clean", .mac): return allowed.clean ? .clean : nil
        case ("Quit", .mac): return allowed.quit ? .quit : nil
        case ("Retry", .server): return allowed.refresh ? .retry : nil
        default: return nil
        }
    }

    /// An id the phone can hand back later without having learned anything.
    /// Hex of a hash, because the row ids the server uses carry the pid, the
    /// boot id and the start time.
    static func opaqueID(_ raw: String) -> String {
        SHA256.hash(data: Data(raw.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Pieces

    private static func headline(_ snapshot: VPSStatusSnapshot, cpu: CompanionServerCPU?, memory: CompanionServerMeter?) -> CompanionServerHeadline? {
        guard !snapshot.host.isEmpty else { return nil }
        let disk = fraction(snapshot.rootDevice?.usedFraction)
        let extra = fraction(snapshot.fleetExtraDevice?.usedFraction)
        return CompanionServerHeadline(
            host: snapshot.host,
            cpuText: cpu?.percent.map { String(format: "%.0f%%", $0) },
            cpuSeverity: cpu?.severity,
            memoryText: memory?.percentText,
            memorySeverity: memory?.severity,
            diskText: disk.map { String(format: "%.0f%% used", $0 * 100) },
            diskSeverity: disk.map { CompanionSnapshotBuilder.severityName(Severity.forDisk($0)) },
            extraDiskText: extra.map { String(format: "%.0f%% used", $0 * 100) },
            extraDiskSeverity: extra.map { CompanionSnapshotBuilder.severityName(Severity.forDisk($0)) }
        )
    }

    private static func cpu(_ cpu: VPSCPU, history: [Double]) -> CompanionServerCPU {
        let percent = nonNegative(cpu.pct)
        return CompanionServerCPU(
            percent: percent,
            percentText: percent.map { String(format: "%.1f%%", $0) },
            severity: percent == nil ? nil : CompanionSnapshotBuilder.severityName(cpu.severity),
            cores: cpu.cores > 0 ? cpu.cores : nil,
            loadText: nonNegative(cpu.load1).map { String(format: "%.2f", $0) },
            history: history.filter(\.isFinite)
        )
    }

    /// Nil when the total is missing: a machine with no memory did not report
    /// zero percent, it did not report.
    private static func memory(_ memory: VPSMemory) -> CompanionServerMeter? {
        guard memory.totalBytes > 0, memory.usedBytes >= 0 else { return nil }
        return CompanionServerMeter(
            percent: nonNegative(memory.usedPercentage),
            percentText: String(format: "%.0f%%", memory.usedPercentage),
            detail: "\(size(memory.usedBytes)) used · \(size(memory.totalBytes)) total",
            severity: CompanionSnapshotBuilder.severityName(memory.severity)
        )
    }

    /// A server with no swap has no percentage to show, and says so.
    private static func swap(_ swap: VPSSwap) -> CompanionServerMeter? {
        guard swap.usedBytes >= 0, swap.totalBytes >= 0 else { return nil }
        guard swap.totalBytes > 0 else { return CompanionServerMeter(detail: "No swap") }
        return CompanionServerMeter(
            percent: nonNegative(swap.usedPercentage),
            percentText: String(format: "%.0f%%", swap.usedPercentage),
            detail: "\(size(swap.usedBytes)) of \(size(swap.totalBytes)) swapped",
            severity: CompanionSnapshotBuilder.severityName(swap.severity)
        )
    }

    private static func pressure(_ pressure: VPSMemoryPressure) -> CompanionServerPressure {
        CompanionServerPressure(
            sampledAt: pressure.sampledAtDate,
            durationSeconds: finite(pressure.durationSeconds),
            swapInText: rate(pressure.swapInBytesPerSecond),
            swapOutText: rate(pressure.swapOutBytesPerSecond),
            memoryStallsText: nonNegative(pressure.memoryFullAvg10).map { String(format: "%.1f%%", $0) }
        )
    }

    private static func rate(_ bytes: Double?) -> String? {
        guard let bytes = nonNegative(bytes), bytes < Double(UInt64.max) else { return nil }
        return HogFormat.memory(UInt64(bytes)) + "/s"
    }

    /// In the Mac card's order: the disks it names first, then anything else
    /// the server reported, so a device the Mac has no title for still shows.
    private static func devices(_ snapshot: VPSStatusSnapshot) -> [CompanionServerDevice] {
        let extra = snapshot.fleetExtraKey
        var labelled: [(key: String, label: String)] = [("root", "Disk")]
        if let extra, extra != "root" { labelled.append((extra, "Fleet Extra")) }
        if extra != "tmp" { labelled.append(("tmp", "Tmpfs")) }
        if extra != "shm" { labelled.append(("shm", "Shared Mem")) }
        let named = Set(labelled.map(\.key))
        let others = snapshot.devices.keys.filter { !named.contains($0) }.sorted()
        let rows: [(key: String, title: String)] = labelled.map { row in
            (row.key, deviceTitle(row.label, mount: snapshot.devices[row.key]?.mount ?? ""))
        } + others.map { key in
            let mount = snapshot.devices[key]?.mount ?? ""
            return (key, mount.isEmpty ? key : mount)
        }
        return rows.compactMap { key, title in
            snapshot.devices[key].map { device(key: key, title: title, $0) }
        }
    }

    /// The path is the one the server reported, because the phone shows the
    /// title and nothing else about where a disk is mounted.
    private static func deviceTitle(_ label: String, mount: String) -> String {
        mount.isEmpty ? label : "\(label) (\(mount))"
    }

    private static func device(key: String, title: String, _ device: VPSDevice) -> CompanionServerDevice {
        let used = fraction(device.usedFraction)
        return CompanionServerDevice(
            id: key,
            title: title,
            mount: device.mount,
            freeText: device.freeBytes >= 0 ? size(device.freeBytes) : nil,
            totalText: device.estimatedTotalBytes.map(size),
            usedPercent: used.map { $0 * 100 },
            usedText: used.map { String(format: "%.0f%% used", $0 * 100) },
            severity: used.map { CompanionSnapshotBuilder.severityName(Severity.forDisk($0)) },
            note: device.note
        )
    }

    /// The Mac names three databases.  Anything else the server sends still
    /// travels, under its own key, rather than vanishing.
    private static func databases(_ databases: [String: Int64], change: (String) -> Double?) -> [CompanionServerSizeRow] {
        let known = [("st_app_db", "Socratic Trade"), ("ct_db", "Congress Trade"), ("um_db", "Usage Monitor")]
        let knownKeys = Set(known.map(\.0))
        let others = databases.keys.filter { !knownKeys.contains($0) }.sorted().map { ($0, $0) }
        return (known + others).compactMap { key, name in
            guard let bytes = databases[key] else { return nil }
            return sizeRow(id: key, name: name, bytes: bytes, percent: change(key))
        }
    }

    private static func directories(_ directories: [VPSDirectory], change: (String) -> Double?) -> [CompanionServerSizeRow] {
        directories.prefix(directoryLimit).map { directory in
            sizeRow(id: directory.path, name: directory.path, bytes: directory.bytes, percent: change(directory.path))
        }
    }

    private static func sizeRow(id: String, name: String, bytes: Int64, percent: Double?) -> CompanionServerSizeRow {
        let percent = finite(percent)
        return CompanionServerSizeRow(
            id: id,
            name: name,
            bytesText: bytes >= 0 ? size(bytes) : nil,
            changeText: SizeGrowthFormat.delta(percent),
            changePercent: percent
        )
    }

    private static func diagnostics(_ diagnostics: VPSStorageDiagnostics) -> CompanionServerStorageDiagnostics {
        let complete = diagnostics.categories.status == "complete"
        return CompanionServerStorageDiagnostics(
            sampledAt: isoDate(diagnostics.sampledAt),
            durationSeconds: finite(diagnostics.durationSeconds),
            categoriesComplete: complete,
            categories: complete ? diagnostics.categories.items.map { category in
                CompanionServerStorageCategory(
                    id: category.id,
                    title: category.title,
                    sizeText: size(category.sizeBytes),
                    reclaimableText: size(category.engineReclaimableBytes)
                )
            } : nil,
            usesContainerd: diagnostics.daemon.usesContainerd,
            blobText: blobText(diagnostics)
        )
    }

    private static func blobText(_ diagnostics: VPSStorageDiagnostics) -> String? {
        guard diagnostics.daemon.usesContainerd == true else { return nil }
        if diagnostics.blobs.status == "complete", let bytes = diagnostics.blobs.allocatedBytes {
            return size(bytes)
        }
        return diagnostics.blobs.status == "incomplete" ? "Reading incomplete" : "Reading unavailable"
    }

    private static func isoDate(_ text: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    private static func tool(_ tool: VPSToolStatus) -> CompanionServerTool {
        let reason = tool.reason?.trimmingCharacters(in: .whitespacesAndNewlines)
        return CompanionServerTool(
            id: tool.id,
            name: tool.name,
            state: tool.state.rawValue,
            stateText: toolStateText(tool.state),
            count: tool.count >= 0 ? tool.count : nil,
            reason: reason?.isEmpty == false ? reason : nil
        )
    }

    /// The same words the Mac's Tools list uses.
    private static func toolStateText(_ state: VPSToolStatus.State) -> String {
        switch state {
        case .running: return "Running"
        case .stopped: return "Not running"
        case .absent: return "Not found"
        case .unknown: return "Unknown"
        }
    }

    private static func process(_ process: VPSProcess, scale: CpuScale, cores: Int?) -> CompanionServerProcess {
        let cpuPercent = nonNegative(process.cpuPercent)
        let memoryBytes = process.memoryBytes.flatMap { $0 >= 0 ? $0 : nil }
        return CompanionServerProcess(
            id: opaqueID(process.id),
            name: process.name,
            owner: process.owner,
            container: process.container?.isEmpty == false ? process.container : nil,
            cpuText: HogFormat.serverCpu(cpuPercent, scale: scale, cores: cores),
            memoryText: memoryBytes.map(size),
            cpuPercent: cpuPercent,
            memoryBytes: memoryBytes,
            swapText: process.swapBytes.flatMap { $0 >= 0 ? size($0) : nil },
            isTamed: process.phoneIsTamed,
            protectionReason: process.protectionReason?.isEmpty == false ? process.protectionReason : nil,
            actions: CompanionServerControl.processActions.filter { action in
                guard process.can(action: CompanionServerActions.macAction(forProcess: action)) else { return false }
                // The phone renders one label per action it is offered: a
                // tamed process offers only the restore, an untamed one only
                // the tame, and an unknown priority offers both rather than
                // guessing.  The Mac's menu applies the same rule.
                switch (action, process.tameState) {
                case ("tame", .tamed), ("untame", .untamed): return false
                default: return true
                }
            }
        )
    }

    private static func workload(_ resource: VPSCoolifyResource, scale: CpuScale, cores: Int?) -> CompanionServerWorkload {
        CompanionServerWorkload(
            id: opaqueID(resource.id),
            name: resource.name,
            type: resource.type.isEmpty ? nil : resource.type,
            status: resource.status.isEmpty ? nil : resource.status,
            isHealthy: resource.status.isEmpty ? nil : resource.isHealthy,
            cpuText: HogFormat.serverCpu(nonNegative(resource.cpuPercent), scale: scale, cores: cores),
            memoryText: resource.memoryBytes.flatMap { $0 >= 0 ? size($0) : nil },
            protectionReason: resource.protectionReason?.isEmpty == false ? resource.protectionReason : nil,
            actions: CompanionServerControl.workloadActions.filter(resource.can(action:))
        )
    }

    // MARK: - Values

    private static func size(_ bytes: Int64) -> String {
        HogFormat.memory(UInt64(max(0, bytes)))
    }

    private static func finite(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return value
    }

    private static func nonNegative(_ value: Double?) -> Double? {
        guard let value = finite(value), value >= 0 else { return nil }
        return value
    }

    private static func fraction(_ value: Double?) -> Double? {
        guard let value = finite(value), (0...1).contains(value) else { return nil }
        return value
    }

    /// The first line that says anything, cut to a length that fits a row.
    private static func oneLine(_ text: String?) -> String? {
        guard let text else { return nil }
        let line = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
        guard let line else { return nil }
        return line.count > errorTextLimit ? String(line.prefix(errorTextLimit)) + "…" : line
    }
}
