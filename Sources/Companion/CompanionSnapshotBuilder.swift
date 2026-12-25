import Foundation
#if canImport(AppKit)
import AppKit
#endif

/// Builds the phone snapshot from the rows the Mac panel is already showing.
enum CompanionSnapshotBuilder {
    @MainActor
    static func automaticCleanup(regimen: CleanRegimen, runner: CleanRegimenRunner,
                                 now: Date) -> CompanionAutomaticCleanupStatus {
        let interval = regimen.effectiveIntervalHours
        // The schedule clock can be reset by enabling the regimen.  Use
        // actual completed records for the end timestamp.
        let lastCompletedAt = runner.recentRuns.lazy.compactMap(completedCleanupEnd).first
            ?? runner.persistedRecentRuns().lazy.compactMap(completedCleanupEnd).first
        let gateRetry = runner.gateRetryDate.map { $0 > now } ?? false
        let partialRetry = runner.partialRetryDate.map { $0 > now } ?? false
        return CompanionAutomaticCleanupStatus(
            observedAt: now,
            isEnabled: regimen.isEnabled,
            isRunning: runner.isRunning,
            isWaiting: regimen.isEnabled && (runner.waitingReason != nil || gateRetry || partialRetry),
            intervalHours: regimen.isEnabled && interval.isFinite && interval > 0 ? interval : nil,
            nextCheckAt: regimen.isEnabled ? runner.nextRunDate : nil,
            lastRunEndedAt: lastCompletedAt
        )
    }

    private static func completedCleanupEnd(_ run: RegimenRun) -> Date? {
        guard !run.cancelled, run.skippedReason == nil else { return nil }
        return run.finishedAt
    }

    static func make(
        hostName: String,
        sampledAt: Date,
        hasBaseline: Bool,
        window: TimeWindow,
        grouping: HogGrouping,
        scale: CpuScale,
        pulse: MachinePulse,
        rows: [HogRow],
        cpuRows: [HogRow]? = nil,
        memoryRows: [HogRow]? = nil,
        storage: CompanionStorageSummary? = nil,
        network: [CompanionNetworkRow]? = nil,
        networkNote: String? = nil,
        cleanProgress: CompanionCleanProgress? = nil,
        remoteQuitAllowed: Bool? = nil,
        remoteCleanAllowed: Bool? = nil,
        remoteEditAllowed: Bool? = nil,
        bandwidth: CompanionBandwidth? = nil,
        cpuHistory: [Double]? = nil,
        settings: CompanionSettingsSummary? = nil,
        remoteMaintainAllowed: Bool? = nil,
        maintain: CompanionMaintainStatus? = nil
    ) -> CompanionSnapshot {
        let cores = max(1, pulse.coreCount)
        let pressure = Severity.forPressure(pulse.pressure)
        return CompanionSnapshot(
            version: CompanionService.version,
            hostName: hostName,
            sampledAt: sampledAt,
            hasBaseline: hasBaseline,
            window: window.rawValue,
            grouping: grouping.rawValue,
            cpuScale: scale.rawValue,
            pulse: CompanionPulse(
                cpuPercent: pulse.cpuPercent,
                cpuText: hasBaseline ? HogFormat.percent(pulse.cpuPercent / 100) : "Measuring…",
                cpuCaption: "of all \(cores) cores",
                cpuSeverity: severityName(Severity.forMachineCpu(pulse.cpuPercent)),
                coreCount: cores,
                memoryPercent: pulse.memoryPercent,
                memoryText: "\(gigabytes(pulse.memoryUsedBytes)) of \(gigabytes(pulse.totalMemoryBytes)) GB",
                memoryCaption: "Memory in use",
                swapText: pulse.swapUsedBytes > 0 ? "\(HogFormat.memory(pulse.swapUsedBytes)) swapped" : nil,
                pressureText: pulse.pressure == .unknown ? nil : "Pressure \(pulse.pressure.label)",
                pressureSeverity: severityName(pressure),
                thermalState: thermalStateName(pulse.thermalState),
                batteryPercent: pulse.batteryPercent,
                isCharging: pulse.isCharging,
                powerSource: pulse.powerSource
            ),
            rows: rows.map { companionRow($0, scale: scale, cores: cores) },
            cpuRows: cpuRows?.map { companionRow($0, scale: scale, cores: cores) },
            memoryRows: memoryRows?.map { companionRow($0, scale: scale, cores: cores) },
            storage: storage ?? currentStorageSummary(),
            network: network,
            networkNote: networkNote,
            remoteQuitAllowed: remoteQuitAllowed,
            remoteCleanAllowed: remoteCleanAllowed,
            remoteEditAllowed: remoteEditAllowed,
            cleanProgress: cleanProgress,
            bandwidth: bandwidth,
            cpuHistory: cpuHistory,
            settings: settings,
            remoteMaintainAllowed: remoteMaintainAllowed,
            maintain: maintain
        )
    }

    /// One Mac row in the phone's shape.  Shared by the active rows and both
    /// authoritative shortlists, so a row carries the same readings and the
    /// same action flags in every list it appears in.
    private static func companionRow(_ row: HogRow, scale: CpuScale, cores: Int) -> CompanionRow {
        let display = displayedCPU(row.cpuPercent, scale: scale, coreCount: cores)
        let severity = Severity.forProcessCpu(display, scale: scale, coreCount: cores)
        return CompanionRow(
            id: row.id,
            name: row.name,
            detail: row.detail,
            cpuText: HogFormat.cpu(row.cpuPercent, scale: scale, coreCount: cores),
            memoryText: HogFormat.memory(row.memoryBytes),
            severity: severityName(severity),
            isApp: row.isApp,
            cpuPercent: row.cpuPercent,
            memoryBytes: row.memoryBytes,
            pid: row.keys.first?.pid,
            canQuit: row.canQuit,
            quitBlockReason: row.quitBlockReason,
            isTamed: row.isTamed,
            isSleepBlocker: row.isSleepBlocker,
            canTame: row.canTame
        )
    }

    static func currentStorageSummary(
        drives: [MountedDriveUsage] = [],
        directories: [DirectoryUsageRow] = [],
        diskSpace: DiskSpace? = nil
    ) -> CompanionStorageSummary? {
        // Prefer the store's off-main reading: asking the volume here runs
        // CacheDelete purgeable accounting on the caller's actor, which
        // hung the panel on a full disk (HOGHUNTER-5).  The direct read
        // remains only for callers with no store reading yet.
        let homeURL = URL(fileURLWithPath: NSHomeDirectory())
        let totalBytes: UInt64
        let freeBytes: UInt64
        if let diskSpace {
            totalBytes = diskSpace.totalBytes
            freeBytes = diskSpace.freeBytes
        } else {
            guard let values = try? homeURL.resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
                  let total = values.volumeTotalCapacity, total > 0 else {
                return nil
            }
            totalBytes = UInt64(total)
            freeBytes = UInt64(max(0, values.volumeAvailableCapacityForImportantUsage ?? Int64(values.volumeAvailableCapacity ?? 0)))
        }
        let usedBytes = totalBytes > freeBytes ? totalBytes - freeBytes : 0
        let usedPct = totalBytes > 0 ? (Double(usedBytes) / Double(totalBytes)) * 100.0 : 0.0
        let exclusions = CleanerExclusions.load()

        let breakdown = CleanCategory.allCases.map { cat in
            CompanionStorageCategorySummary(
                id: cat.rawValue,
                title: cat.title,
                description: cat.description,
                icon: cat.icon,
                isExcluded: exclusions.isCategoryExcluded(cat),
                isExtremeOnly: cat.isExtremeOnly
            )
        }

        return CompanionStorageSummary(
            freeBytes: freeBytes,
            totalBytes: totalBytes,
            usedBytes: usedBytes,
            freeText: HogFormat.memory(freeBytes) + " Free",
            totalText: HogFormat.memory(totalBytes) + " Total",
            usedText: HogFormat.memory(usedBytes) + " Used",
            usedPercent: usedPct,
            excludedCategories: Array(exclusions.excludedCategories),
            excludedPathsCount: exclusions.excludedPaths.count,
            categoryBreakdown: breakdown,
            excludedPaths: Array(exclusions.excludedPaths).sorted(),
            topApps: Self.cachedTopApps(),
            topAppsScannedAt: Self.topAppsCache?.at,
            drives: Self.driveRows(drives, homeURL: homeURL, totalBytes: totalBytes, freeBytes: freeBytes, usedPercent: usedPct),
            topDirectories: Self.directoryRows(directories),
            categoryTotals: Self.cachedCategoryTotals()
        )
    }

    /// The drives the phone can see, each with the path it is mounted at.
    ///
    /// The boot volume comes first because it is the one the storage summary
    /// itself describes, and the mounted volumes follow.  The mount path is
    /// the point of the row: the old Mac layout listed the drives with where
    /// they were mounted, and the new dashboard shows only capacity cards.
    private static func driveRows(
        _ drives: [MountedDriveUsage],
        homeURL: URL,
        totalBytes: UInt64,
        freeBytes: UInt64,
        usedPercent: Double
    ) -> [CompanionDriveRow] {
        let volumeName = (try? homeURL.resourceValues(forKeys: [.volumeNameKey]))?.volumeName ?? "Macintosh HD"
        var rows = [CompanionDriveRow(
            id: "/",
            name: volumeName,
            path: "/",
            totalBytes: totalBytes,
            availableBytes: freeBytes,
            usedPercent: usedPercent,
            severity: severityName(for: bootSeverity(usedPercent)),
            isLocal: true
        )]
        for drive in drives {
            rows.append(CompanionDriveRow(
                id: drive.path,
                name: drive.name,
                path: drive.path,
                totalBytes: drive.totalBytes.map { UInt64(max(0, $0)) },
                availableBytes: drive.availableBytes.map { UInt64(max(0, $0)) },
                usedPercent: drive.usedPercent,
                severity: severityName(for: drive.severity),
                isLocal: false
            ))
        }
        return rows
    }

    /// The host's largest directories, with the same short status line the
    /// Mac's own rows show.  The Mac keeps that line in a tooltip now; the
    /// phone shows it under the row, which is what the old layout did.
    private static func directoryRows(_ directories: [DirectoryUsageRow]) -> [CompanionDirectoryRow] {
        directories.compactMap { row in
            guard let bytes = row.bytes, !row.isUnavailable else { return nil }
            let name = row.title == "Derived Data" ? row.title : displayPath(row.displayPath)
            return CompanionDirectoryRow(
                id: row.displayPath,
                name: name,
                path: row.path,
                bytes: UInt64(max(0, bytes)),
                bytesText: HogFormat.memory(UInt64(max(0, bytes))),
                detail: row.statusLine
            )
        }
    }

    /// The same shortening the Mac's own rows use: the home directory
    /// becomes "~" and "/private/tmp" becomes "/tmp".
    private static func displayPath(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path == "/private/tmp" ? "/tmp" : path
    }

    /// The severity of a mounted drive, in the words the snapshot uses.
    private static func severityName(for severity: MountedDriveUsage.Severity) -> String {
        switch severity {
        case .normal: return "normal"
        case .warning: return "warning"
        case .critical: return "critical"
        case .unavailable: return "unavailable"
        }
    }

    /// The boot volume's severity, on the same thresholds a mounted drive uses:
    /// 95% used is critical and 85% is a warning.
    private static func bootSeverity(_ usedPercent: Double) -> MountedDriveUsage.Severity {
        if usedPercent >= 95 { return .critical }
        if usedPercent >= 85 { return .warning }
        return .normal
    }

    private static func displayedCPU(_ perCore: Double, scale: CpuScale, coreCount: Int) -> Double {
        switch scale {
        case .perCore:
            return perCore
        case .machineShare:
            return perCore / Double(max(1, coreCount))
        }
    }

    static func severityName(_ severity: Severity) -> String {
        switch severity {
        case .calm: return "calm"
        case .elevated: return "elevated"
        case .hot: return "hot"
        }
    }

    private static func thermalStateName(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "nominal"
        case .fair: return "fair"
        case .serious: return "serious"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    /// Same rounding the Mac memory caption uses: integer when the value is whole.
    private static func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        if value == value.rounded() {
            return String(format: "%.0f", value)
        }
        return String(format: "%.1f", value)
    }

    // MARK: - Top apps storage cache
    //
    // The Mac pane refreshes its App Storage list every five minutes via
    // `StorageStore`.  The phone wants the same top-N snapshot, so we cache
    // it here rather than run the scanner on every phone poll.  The cache is
    // read on the main actor (the snapshot builder is called from
    // `HogStore.publishCompanion`, which is `@MainActor`) and written from the
    // scanner's background queue.
    //
    // The walk is expensive.  On a full Mac it holds about half a core for a
    // minute or more and opens every folder under hundreds of apps (HH-305),
    // so it runs only while a phone is reading the snapshot.  A fetch marks
    // the list as wanted (`noteSnapshotServed`); nothing else starts a walk.

    private struct TopAppsCacheEntry {
        /// When the walk started.  The next one is timed from here, so a slow
        /// Mac does not get a second walk right on the heels of the first.
        var startedAt: Date
        /// When the walk finished and these rows were stored.  What the phone
        /// reads as `topAppsScannedAt`.
        var at: Date
        var rows: [CompanionAppStorageRow]
        var categoryTotals: [CompanionStorageCategoryTotal]
    }

    /// What a refresh request amounts to right now.
    enum TopAppsDecision: Equatable {
        /// The list is younger than `topAppsWalkInterval`; keep it.
        case fresh
        /// A walk is running.
        case inFlight
        /// No phone fetched the snapshot within `topAppsReaderWindow`.
        case noReader
        /// Start a walk.
        case walk
    }

    nonisolated(unsafe) private static var topAppsCache: TopAppsCacheEntry?
    /// When a phone last fetched the snapshot.  Written on the server queue and
    /// read on the main actor, so it sits behind the lock the companion server
    /// already uses for values two queues share.
    private static let topAppsLastServed = CompanionLocked<Date?>(nil)
    /// The shortest time from the start of one walk to the start of the next.
    /// The old five-minute timer worked out to about this, once the walk's own
    /// duration was counted.
    private static let topAppsWalkInterval: TimeInterval = 10 * 60
    /// A phone fetches every second or two while it is open.  This long after
    /// its last fetch it counts as closed, and the five-minute timer in
    /// `HogStore` stops asking for the list.
    private static let topAppsReaderWindow: TimeInterval = 2 * 60
    /// Enough rows for the phone's All/Running browser to be useful; the
    /// Storage pane on the Mac keeps the full list.
    private static let topAppsLimit = 40
    private static let topAppsQueue = DispatchQueue(label: "hoghunter.companion.topapps", qos: .utility)
    nonisolated(unsafe) private static var topAppsScanInFlight = false
    /// What a refresh walks.  Tests replace it; nothing else does.
    nonisolated(unsafe) static var topAppsWalker: @Sendable (_ runningBundleIds: Set<String>) -> [StorageUsage] = Self.walkInstalledApps

    private static func walkInstalledApps(_ runningBundleIds: Set<String>) -> [StorageUsage] {
        StorageScanner().installedApps(runningBundleIds: runningBundleIds)
    }

    /// Returns the cached top-app rows without scanning.  The phone poll
    /// reads this on every request, so it has to be free.
    static func cachedTopApps() -> [CompanionAppStorageRow] {
        topAppsCache?.rows ?? []
    }

    /// The category totals from the same scan as `cachedTopApps`, or nil before
    /// the first scan lands.  Free to call, like `cachedTopApps`.
    static func cachedCategoryTotals() -> [CompanionStorageCategoryTotal]? {
        topAppsCache?.categoryTotals
    }

    /// The Mac's own category totals, in the phone's shape.  The Mac sums them
    /// over the apps its Storage tab shows, and so does the phone.
    static func categoryTotals(from apps: [StorageUsage]) -> [CompanionStorageCategoryTotal] {
        StorageStore.categoryTotals(from: Array(apps.prefix(StorageStore.displayedLimit))).map { total in
            CompanionStorageCategoryTotal(
                id: total.category.rawValue,
                title: total.category.displayName,
                bytes: total.bytes,
                text: HogFormat.memory(total.bytes)
            )
        }
    }

    /// A phone fetched the snapshot and got a 200, with any credential.
    /// Called on the server queue.  Until this has been called within
    /// `topAppsReaderWindow`, `refreshTopApps` starts nothing.
    static func noteSnapshotServed(now: Date = Date()) {
        topAppsLastServed.value = now
    }

    /// Whether `refreshTopApps` would start a walk right now, so a caller can
    /// skip the work of gathering what a walk needs.
    static func topAppsWantsWalk(now: Date = Date()) -> Bool {
        topAppsDecision(
            cacheStartedAt: topAppsCache?.startedAt,
            inFlight: topAppsScanInFlight,
            lastServedAt: topAppsLastServed.value,
            now: now
        ) == .walk
    }

    /// Whether a walk should start: the list is older than `topAppsWalkInterval`
    /// or was never made, none is running, and a phone fetched the snapshot
    /// recently enough to still be looking.
    static func topAppsDecision(cacheStartedAt: Date?, inFlight: Bool, lastServedAt: Date?, now: Date) -> TopAppsDecision {
        if let cacheStartedAt, now.timeIntervalSince(cacheStartedAt) < topAppsWalkInterval {
            return .fresh
        }
        if inFlight { return .inFlight }
        guard let lastServedAt, now.timeIntervalSince(lastServedAt) < topAppsReaderWindow else {
            return .noReader
        }
        return .walk
    }

    /// Starts one `StorageScanner` walk on a utility queue when
    /// `topAppsDecision` says `.walk`; any other answer returns at once and
    /// leaves the cached rows alone.  `runningBundleIds` is evaluated only
    /// when a walk starts, and on the caller's thread: the running-app table
    /// belongs to the main actor, and the walk must not read it from its own
    /// queue.  The heavy work happens off-thread.
    static func refreshTopApps(runningBundleIds: @autoclosure @escaping () -> Set<String>, now: Date = Date()) {
        guard topAppsDecision(
            cacheStartedAt: topAppsCache?.startedAt,
            inFlight: topAppsScanInFlight,
            lastServedAt: topAppsLastServed.value,
            now: now
        ) == .walk else { return }
        topAppsScanInFlight = true
        let startedAt = now
        let running = runningBundleIds()
        let limit = topAppsLimit
        let walker = topAppsWalker
        topAppsQueue.async {
            let ordered = walker(running).sorted { $0.totalBytes > $1.totalBytes }
            let totals = categoryTotals(from: ordered)
            let top = ordered
                .prefix(limit)
                .map { usage -> CompanionAppStorageRow in
                    CompanionAppStorageRow(
                        id: usage.id,
                        name: usage.name,
                        bundleId: usage.bundleId,
                        totalBytes: usage.totalBytes,
                        bundleBytes: usage.bundleBytes,
                        hiddenBytes: usage.hiddenBytes,
                        totalText: HogFormat.memory(usage.totalBytes),
                        bundleText: HogFormat.memory(usage.bundleBytes),
                        hiddenText: HogFormat.memory(usage.hiddenBytes),
                        anyApproximate: usage.anyApproximate,
                        isHiddenHeavy: usage.isHiddenHeavy,
                        isRunning: usage.isRunning
                    )
                }
            DispatchQueue.main.async {
                topAppsCache = TopAppsCacheEntry(startedAt: startedAt, at: Date(), rows: Array(top), categoryTotals: totals)
                topAppsScanInFlight = false
            }
        }
    }

    /// Drops the in-memory top-app cache.  The next snapshot a phone fetches
    /// starts a new walk; until then the list stays empty.
    static func invalidateTopAppsCache() {
        topAppsCache = nil
    }

    /// For tests: no list, no reader, nothing in flight, and the real walker.
    static func resetTopAppsForTesting() {
        invalidateTopAppsCache()
        topAppsLastServed.value = nil
        topAppsScanInFlight = false
        topAppsWalker = Self.walkInstalledApps
    }
}
