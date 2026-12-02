import AppKit
import SwiftUI

/// Which part of the server snapshot a card shows.
///
/// The dashboard's server sections each ask for the part that belongs to
/// them, so no two sections show the same readings and every section says
/// something different from the one before it.
enum VPSResourceSection: String {
    /// Everything the snapshot carries: the headline readings, the app
    /// databases, the largest directories and the tool states.
    case all
    /// CPU, memory and swap: the readings that describe what the server is
    /// doing right now.
    case activity
    /// The server's disks, its app databases and its largest directories.
    case storage
    /// The tool states: the maintenance work the server runs.
    case maintenance

    /// Whether this section shows the server's headline readings.
    var showsHeadline: Bool { self == .all || self == .activity }
    /// Whether this section shows the server's disks.
    var showsDevices: Bool { self == .all || self == .storage }
    /// Whether this section shows the app databases.
    var showsDatabases: Bool { self == .all || self == .storage }
    /// Whether this section shows the largest directories.
    var showsDirectories: Bool { self == .all || self == .storage }
    /// Whether this section shows the tool states.
    var showsTools: Bool { self == .all || self == .maintenance }
    /// Whether this section shows the Coolify workloads the server runs.
    var showsCoolify: Bool { self == .all || self == .activity }
    /// Whether this section shows the server's own processes.
    var showsProcesses: Bool { self == .all || self == .activity }
}

/// Remote VPS resource-usage card showing CPU, RAM (including swap),
/// and storage from `/root/vps-storage-status.json`.
struct VPSResourceCardView: View {
    @ObservedObject var store: VPSStatusStore
    @Environment(\.openSettings) private var openSettings
    /// Which part of the snapshot this card shows.
    var section: VPSResourceSection = .all
    /// The store's shared controls when the caller passes them, so the
    /// card's menus refuse while another surface's server action runs.
    @StateObject private var control: ServerControl
    @StateObject private var maintenance: ServerMaintenanceControl
    @State private var showFullError = false
    @State private var processSample: ProcessSampleReport?
    @AppStorage(ServerProcessRank.preferenceKey) private var processRank: ServerProcessRank = .cpu
    /// The CPU Scale setting, passed in from `HogStore` rather than read
    /// from defaults here: the store writes through its own injected
    /// defaults, which a render test's card would not see.  Server numbers
    /// divide by the server's cores, never the Mac's.
    var cpuScale: CpuScale = .perCore

    @MainActor
    init(store: VPSStatusStore, section: VPSResourceSection = .all,
         control: ServerControl? = nil, maintenance: ServerMaintenanceControl? = nil,
         cpuScale: CpuScale = .perCore) {
        _store = ObservedObject(wrappedValue: store)
        self.section = section
        self.cpuScale = cpuScale
        _control = StateObject(wrappedValue: control ?? ServerControl())
        _maintenance = StateObject(wrappedValue: maintenance ?? ServerMaintenanceControl())
    }

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                cardHeader
                if store.configuredHost.isEmpty {
                    unconfiguredView
                } else if let err = store.errorMessage, store.snapshot == nil {
                    errorView(err)
                } else if store.isLoading && store.snapshot == nil {
                    loadingView
                } else if let snapshot = store.snapshot {
                    snapshotContent(snapshot)
                    if section == .activity {
                        ServerControlOutcomeView(control: control)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(4)
        }
        .sheet(item: $processSample) { ProcessSampleReportView(report: $0) }
        .overlay(alignment: .bottomLeading) {
            if section != .activity, let outcome = control.lastOutcome {
                Text(outcome.message)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                    .padding(4)
            }
        }
    }

    private var cardHeader: some View {
        HStack(spacing: 6) {
            Image(systemName: "server.rack")
                .font(.system(size: 12))
                .foregroundStyle(Color.accentColor)
            Text(store.snapshot?.host ?? (store.configuredHost.isEmpty ? "Server Resources" : store.configuredHost))
                .font(.system(size: 13, weight: .semibold))
                .lineLimit(1)
                .accessibilityAddTraits(.isHeader)
            if store.isLoading {
                ProgressView()
                    .controlSize(.small)
            }
            Spacer()
            if let snapshot = store.snapshot {
                if readingIsStale(snapshot) {
                    Text("Stale · \(sampleTime(snapshot))")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(.primary)
                        .help(staleReason)
                        .accessibilityLabel("Stale server reading, \(sampleTime(snapshot))")
                        .accessibilityValue(staleReason)
                } else {
                    Text(sampleTime(snapshot))
                        .font(.system(size: 10))
                        .foregroundStyle(Color.secondary)
                }
            }
            Button("Refresh Server Reading", systemImage: "arrow.clockwise") {
                store.fetch(force: true)
            }
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Refresh remote server resource status")
            .disabled(store.isLoading || store.configuredHost.isEmpty)
        }
    }

    private func sampleTime(_ snapshot: VPSStatusSnapshot) -> String {
        guard let sampledAt = snapshot.generatedAtDate else { return "Sample Time Unavailable" }
        let age = Date().timeIntervalSince(sampledAt)
        if age < -CompanionServerStatus.futureTolerance { return "Sample Time Ahead of Clock" }
        if age < 5 { return "Sampled just now" }
        return "Sampled \(snapshot.relativeTimeString())"
    }

    private func readingIsStale(_ snapshot: VPSStatusSnapshot) -> Bool {
        store.isStale || store.lastReadError != nil
            || CompanionServerStatus.readingState(generatedAt: snapshot.generatedAtDate, now: Date()) != .ok
    }

    /// Why the on-screen reading is stale, for the tooltip and screen
    /// readers.  The body stays generic: a refresh failure is raw SSH text
    /// and can name host internals, so only its first line travels here.
    private var staleReason: String {
        if let line = store.errorMessage?.split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }) {
            return "Refresh Failed.\u{00A0}\(line)"
        }
        return "Refresh overdue.\u{00A0} Showing the last successful reading."
    }

    private var unconfiguredView: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No remote server configured.\u{00A0} Set an SSH host in Settings to monitor server CPU, RAM, and storage.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Button("Configure in Settings…") {
                HogActions.openSettings(tab: .maintenance, using: openSettings)
            }
            .buttonStyle(.link)
            .font(.system(size: 11))
        }
        .padding(.vertical, 4)
    }

    private func errorView(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))
            VStack(alignment: .leading, spacing: 2) {
                Text("Unable to read server snapshot")
                    .font(.system(size: 11, weight: .semibold))
                Text(message)
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(showFullError ? nil : 2)
                    .textSelection(.enabled)
                if message.count > 120 {
                    Button(showFullError ? "Show Less" : "Show More") {
                        showFullError.toggle()
                    }
                    .controlSize(.small)
                    .buttonStyle(.link)
                }
            }
            Spacer()
            Button("Retry") {
                store.fetch(force: true)
            }
            .controlSize(.small)
        }
        .padding(.vertical, 4)
    }

    private var loadingView: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            Text("Connecting to remote host…")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func snapshotContent(_ snapshot: VPSStatusSnapshot) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            // Three metrics across uses the panel's width before adding height.
            // Missing readings do not reserve empty metric cards.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .top), count: 3), spacing: 8) {
                if section.showsHeadline, let cpu = snapshot.cpu { cpuBox(cpu) }
                if section.showsHeadline, let mem = snapshot.memory { memoryBox(mem) }
                if section.showsDevices, let root = snapshot.rootDevice { deviceBox(root, title: "Disk (/)") }
                if section.showsDevices, let fleetExtra = snapshot.fleetExtraDevice {
                    deviceBox(fleetExtra, title: "Fleet Extra (/mnt/fleet-extra)", tooltip: fleetExtra.note)
                }
                if section.showsHeadline, let swap = snapshot.swap { swapBox(swap) }
                if section.showsDevices, let tmp = snapshot.tmpDevice {
                    deviceBox(tmp, title: "Tmpfs (/tmp)", tooltip: tmp.note)
                }
                if section.showsDevices, let shm = snapshot.shmDevice {
                    deviceBox(shm, title: "Shared Mem (/dev/shm)", tooltip: shm.note)
                }
            }

            if section.showsHeadline, let pressure = snapshot.memoryPressure {
                pagingReadings(pressure)
            }
            if section.showsDevices, let diagnostics = snapshot.storageDiagnostics {
                storageReadings(diagnostics)
            }

            // A section only carries the readings it owns, so two sections
            // never show the same rows.
            let dbs = section.showsDatabases ? (snapshot.appDbs ?? [:]) : [:]
            let tools = section.showsTools ? (snapshot.toolStatuses ?? []) : []
            let dirs = section.showsDirectories ? (snapshot.largestDirs ?? []) : []
            let workloads = section.showsCoolify ? (snapshot.coolify ?? []) : []
            if section.showsProcesses {
                let processes = processRank.sorted(snapshot.processes ?? [])
                let isStale = readingIsStale(snapshot)
                if section == .activity {
                    Divider()
                    processHeading(processCount: processes.count, readingIsStale: isStale)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            processRows(processes, readingIsStale: isStale)
                            if !workloads.isEmpty { coolifyView(workloads, readingIsStale: isStale) }
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .frame(maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityLabel("Server processes and Coolify workloads")
                } else {
                    if !processes.isEmpty {
                        processHeading(processCount: processes.count, readingIsStale: isStale)
                        processRows(processes, readingIsStale: isStale)
                    }
                    if !workloads.isEmpty { coolifyView(workloads, readingIsStale: isStale) }
                }
            }
            if !dirs.isEmpty && (!dbs.isEmpty || !tools.isEmpty) {
                HStack(alignment: .top, spacing: 16) {
                    supportingReadings(dbs: dbs, tools: tools)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    largestDirsView(dirs)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            } else {
                supportingReadings(dbs: dbs, tools: tools)
                if !dirs.isEmpty { largestDirsView(dirs) }
            }
        }
    }

    private func pagingReadings(_ pressure: VPSMemoryPressure) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(pressure.isFresh() ? "Paging Activity" : "Paging Activity · Earlier Reading")
                .font(.system(size: 11, weight: .semibold))
            HStack(spacing: 12) {
                Text("Swap in: " + pagingRate(pressure.swapInBytesPerSecond))
                Text("Swap out: " + pagingRate(pressure.swapOutBytesPerSecond))
                if let stalls = pressure.memoryFullAvg10, stalls.isFinite, stalls >= 0 {
                    Text(String(format: "Memory stalls: %.1f%%", stalls))
                }
            }.font(.system(size: 10).monospacedDigit()).foregroundStyle(.secondary)
            if let sampledAt = pressure.sampledAtDate {
                Text("Measured " + sampledAt.formatted(date: .abbreviated, time: .shortened))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }

    private func storageReadings(_ diagnostics: VPSStorageDiagnostics) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(diagnostics.isFresh() ? "Container Storage" : "Container Storage · Earlier Reading")
                .font(.system(size: 12, weight: .semibold))
                .accessibilityAddTraits(.isHeader)
            if diagnostics.categories.status == "complete" {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    GridRow {
                        Text("Category").gridColumnAlignment(.leading)
                        Text("Size").gridColumnAlignment(.trailing)
                        Text("Engine Reclaimable").gridColumnAlignment(.trailing)
                    }
                    .fontWeight(.semibold)
                    ForEach(diagnostics.categories.items) { row in
                        GridRow {
                            Text(row.title)
                            Text(HogFormat.memory(UInt64(max(0, row.sizeBytes)))).monospacedDigit()
                            Text(HogFormat.memory(UInt64(max(0, row.engineReclaimableBytes)))).monospacedDigit()
                        }
                    }
                }
            } else {
                Text("Docker Storage Totals Unavailable")
            }
            if diagnostics.daemon.usesContainerd == true {
                if diagnostics.blobs.status == "complete", let bytes = diagnostics.blobs.allocatedBytes {
                    Text("Containerd blobs: " + HogFormat.memory(UInt64(max(0, bytes))))
                        .monospacedDigit()
                } else {
                    Text(diagnostics.blobs.status == "incomplete" ? "Containerd Blob Reading Incomplete" : "Containerd Blob Reading Unavailable")
                }
                Text("The containerd figure measures blob storage only.")
                    .foregroundStyle(.secondary)
            }
            Text("Readings can overlap.\u{00A0} Cleanup uses separate eligibility checks.")
                .foregroundStyle(.secondary)
        }
        .font(.system(size: 11))
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func pagingRate(_ bytes: Double?) -> String {
        guard let bytes, bytes.isFinite, bytes >= 0, bytes < Double(UInt64.max) else { return "unavailable" }
        return HogFormat.memory(UInt64(bytes)) + "/s"
    }

    private func supportingReadings(dbs: [String: Int64], tools: [VPSToolStatus]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !dbs.isEmpty { appDbsRow(dbs) }
            if !tools.isEmpty { toolsView(tools) }
        }
    }

    private func cpuBox(_ cpu: VPSCPU) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("CPU")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                // Value digits read in the primary color (Jay, 2026-11-20:
                // black numbers; the yellow was too hard to read).  The
                // severity color stays on the progress bar.
                Text(String(format: "%.1f%%", cpu.pct))
                    .font(.system(size: 11, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
            }
            DashboardCpuHistoryView(history: store.cpuHistory, height: 26)
            Text("\(cpu.cores) cores • 1m load: \(String(format: "%.2f", cpu.load1))")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .accessibilityElement(children: .combine)
    }

    private func memoryBox(_ mem: VPSMemory) -> some View {
        let hasReading = mem.totalBytes > 0 && mem.usedBytes >= 0
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("RAM")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if hasReading {
                    Text(String(format: "%.0f%%", mem.usedPercentage))
                        .font(.system(size: 11, weight: .bold, design: .rounded))
                }
            }
            if hasReading {
                ProgressView(value: min(max(mem.usedPercentage / 100, 0), 1))
                    .tint(mem.severity.color)
                Text("\(HogFormat.memory(UInt64(mem.usedBytes))) used of \(HogFormat.memory(UInt64(mem.totalBytes)))")
                    .font(.system(size: 11).monospacedDigit())
            } else {
                Text("RAM Reading Unavailable")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .accessibilityElement(children: .combine)
    }

    private func deviceBox(_ device: VPSDevice, title: String, tooltip: String? = nil) -> some View {
        let fraction = device.freeBytes >= 0 ? device.usedFraction : nil
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                if let frac = fraction {
                    Text(String(format: "%.0f%% used", frac * 100))
                        .font(.system(size: 10, weight: .medium, design: .rounded))
                        .foregroundStyle(.primary)
                }
            }
            if let frac = fraction {
                ProgressView(value: frac)
                    .tint(Severity.forDisk(frac).color)
            }
            VStack(alignment: .leading, spacing: 2) {
                if device.freeBytes >= 0 {
                    Text("\(HogFormat.memory(UInt64(device.freeBytes))) free")
                } else {
                    Text("Free Space Unavailable")
                        .foregroundStyle(.secondary)
                }
                if let total = device.estimatedTotalBytes, total > 0 {
                    Text("\(HogFormat.memory(UInt64(total))) estimated total")
                }
            }
            .font(.system(size: 11).monospacedDigit())
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .help(tooltip ?? device.note ?? title)
        .accessibilityElement(children: .combine)
    }

    private func swapBox(_ swap: VPSSwap) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Swap")
                    .font(.system(size: 11, weight: .semibold))
                Spacer()
                Text(String(format: "%.0f%%", swap.usedPercentage))
                    .font(.system(size: 11, weight: .medium, design: .rounded))
                    .foregroundStyle(.primary)
            }
            ProgressView(value: min(max(swap.usedPercentage / 100, 0), 1))
                .tint(swap.severity.color)
            Text("\(HogFormat.memory(UInt64(swap.usedBytes))) of \(HogFormat.memory(UInt64(swap.totalBytes))) swapped")
                .font(.system(size: 10).monospacedDigit())
                .foregroundStyle(.secondary)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
        .accessibilityElement(children: .combine)
    }

    private func appDbsRow(_ dbs: [String: Int64]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                Text("App Databases")
                    .font(.system(size: 11, weight: .semibold))
                Text("\u{00A0} (daily change)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            ForEach([("st_app_db", "Socratic Trade"), ("ct_db", "Congress Trade"), ("um_db", "Usage Monitor")], id: \.0) { key, name in
                if let bytes = dbs[key] {
                    SizeUsageRow(name: name, bytes: bytes, percentChange: store.databasePercentChange(key: key))
                }
            }
        }
    }

    private func largestDirsView(_ dirs: [VPSDirectory]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                Text("Directories")
                    .font(.system(size: 11, weight: .semibold))
                Text("\u{00A0} (daily change)")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }
            ForEach(dirs) { dir in
                SizeUsageRow(name: dir.path, bytes: dir.bytes,
                             percentChange: store.directoryPercentChange(path: dir.path))
            }
        }
    }

    private func toolsView(_ tools: [VPSToolStatus]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Tools")
                .font(.system(size: 11, weight: .semibold))
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 6) {
                ForEach(tools) { tool in
                    HStack(spacing: 5) {
                        Circle()
                            .fill(toolColor(tool.state))
                            .frame(width: 6, height: 6)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tool.name)
                            Text(toolStatusLabel(tool.state))
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            // An unknown state is only useful when it says
                            // why it is unknown.  The reason is short enough
                            // to read in place and long enough to act on.
                            if tool.state == .unknown, let reason = tool.reason, !reason.isEmpty {
                                Text(reason)
                                    .font(.system(size: 9))
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(2)
                            }
                        }
                        if tool.state == .running, tool.count > 1 {
                            Text("\(tool.count)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                    }
                    .font(.system(size: 11))
                    .help("\(tool.name): \(toolStatusLabel(tool.state))\(tool.reason.map { " — \($0)" } ?? "")")
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(tool.name), \(toolStatusLabel(tool.state))")
                    .accessibilityValue(tool.state == .running && tool.count > 1 ? "\(tool.count) processes" : (tool.reason ?? ""))
                }
            }
        }
    }

    /// The Coolify workloads this host runs, and how each is doing.
    private func coolifyView(_ resources: [VPSCoolifyResource], readingIsStale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Coolify Workloads")
                .font(.system(size: 11, weight: .semibold))
            VStack(alignment: .leading, spacing: 3) {
                ForEach(resources) { resource in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(resource.isHealthy ? Color.green : Color.orange)
                            .frame(width: 6, height: 6)
                        Text(resource.name)
                            .font(.system(size: 11))
                            .lineLimit(1)
                        Text(resource.type)
                            .font(.system(size: 9))
                            .foregroundStyle(.tertiary)
                        Spacer(minLength: 4)
                        if resource.isAtCpuCap {
                            atCapChip(resource)
                        }
                        if let cpu = HogFormat.serverCpu(resource.cpuPercent, scale: cpuScale, cores: serverCores) {
                            Text(cpu)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .help(HogFormat.serverCpuHelp(resource.cpuPercent, scale: cpuScale, cores: serverCores,
                                                              limitCores: resource.cpuLimitCores) ?? cpu)
                                .accessibilityLabel(HogFormat.serverCpuSpoken(cpu, scale: cpuScale, cores: serverCores))
                        }
                        if let memory = resource.memoryBytes {
                            Text(HogFormat.memory(UInt64(max(0, memory))))
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                        ServerWorkloadActions(resource: resource, host: store.configuredHost, control: control,
                                              maintenance: maintenance, readingIsStale: readingIsStale,
                                              didAct: { store.fetch(force: true) })
                    }
                    .help("\(resource.name): \(resource.status)")
                }
            }
        }
    }

    /// The server's own core count, which Per Machine divides by.  Nil when
    /// the reading does not say, and then the numbers stay per core.
    private var serverCores: Int? {
        guard let cores = store.snapshot?.cpu?.cores, cores > 0 else { return nil }
        return cores
    }

    /// A small caution chip for a workload using nearly all the CPU its cap
    /// allows.  Sized to the row's own text, so the row does not grow.
    private func atCapChip(_ resource: VPSCoolifyResource) -> some View {
        let used = resource.cpuPercent.map { HogFormat.coreAmount($0 / 100) } ?? "—"
        let cap = resource.cpuLimitCores.map(HogFormat.coreAmount) ?? "—"
        let detail = "Using about \(used) of the \(cap) cores its limit allows."
        return Text("At Cap")
            .font(.system(size: 9, weight: .semibold))
            .foregroundStyle(Color.orange)
            .padding(.horizontal, 4)
            .background(Capsule().fill(Color.orange.opacity(0.15)))
            .fixedSize()
            .help(detail)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("At its CPU cap")
            .accessibilityValue(detail)
    }

    private func processHeading(processCount: Int, readingIsStale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Top Processes")
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                Text("Rank by")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Picker("Rank Server Processes By", selection: $processRank) {
                    Text("CPU").tag(ServerProcessRank.cpu)
                    Text("Memory").tag(ServerProcessRank.memory)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .controlSize(.small)
                .fixedSize()
                .disabled(processCount == 0)
            }
            if processCount > 0 {
                let caption = HogFormat.serverCpuCaption(scale: cpuScale, cores: serverCores)
                Text(processCount == 1 ? "1 sampled process · \(caption)" : "\(processCount) sampled processes · \(caption)")
                    .foregroundStyle(.secondary)
                if readingIsStale {
                    Text("Refresh the server reading to use process actions.")
                } else if control.isWorking || maintenance.isWorking {
                    Text("A server action is in progress.")
                }
            }
        }
        .font(.system(size: 11))
    }

    private func processRows(_ processes: [VPSProcess], readingIsStale: Bool) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(processes) { process in
                processRow(process, readingIsStale: readingIsStale)
            }
            if processes.isEmpty {
                Text("No processes in the server’s latest reading.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func processRow(_ process: VPSProcess, readingIsStale: Bool) -> some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Text(process.name)
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .layoutPriority(1)
                    .help(process.name)
                if let container = process.container, !container.isEmpty {
                    Text(container)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .help(container)
                }
                if let reason = process.protectionReason, !reason.isEmpty {
                    Label("Protected", systemImage: "lock")
                        .fixedSize()
                        .help(reason)
                        .accessibilityValue(reason)
                }
                if process.tameState == .tamed {
                    Text("Tamed")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 10))
            .accessibilityElement(children: .combine)
            Spacer(minLength: 4)
            let cpu = HogFormat.serverCpu(process.cpuPercent, scale: cpuScale, cores: serverCores)
            let memory = process.memoryBytes.flatMap(processByteText)
            Text(cpu.map { "\($0) CPU" } ?? "— CPU")
                .fontWeight(processRank == .cpu ? .semibold : .regular)
                .help(HogFormat.serverCpuHelp(process.cpuPercent, scale: cpuScale, cores: serverCores) ?? "CPU unavailable")
                .accessibilityLabel(cpu.map { HogFormat.serverCpuSpoken($0, scale: cpuScale, cores: serverCores) } ?? "CPU unavailable")
            Text(memory.map { "\($0) RAM" } ?? "— RAM")
                .fontWeight(processRank == .memory ? .semibold : .regular)
                .accessibilityLabel(memory.map { "\($0) of RAM" } ?? "RAM unavailable")
            if let swap = process.swapBytes.flatMap(processByteText) {
                Text("\(swap) Swap")
                    .foregroundStyle(.secondary)
            }
            ServerProcessActions(process: process, host: store.configuredHost, control: control,
                                 maintenance: maintenance, readingIsStale: readingIsStale,
                                 didAct: { store.fetch(force: true) },
                                 showSample: { processSample = $0 })
        }
        .font(.system(size: 11).monospacedDigit())
    }

    private func processByteText(_ bytes: Int64) -> String? {
        guard bytes >= 0 else { return nil }
        return HogFormat.memory(UInt64(bytes))
    }

    private func toolStatusLabel(_ state: VPSToolStatus.State) -> String {
        switch state {
        case .running: return "running"
        case .stopped: return "not running"
        case .absent: return "not found"
        case .unknown: return "unknown"
        }
    }

    private func toolColor(_ state: VPSToolStatus.State) -> Color {
        switch state {
        case .running: return .green
        case .stopped: return .secondary
        case .absent: return .secondary.opacity(0.4)
        case .unknown: return .orange
        }
    }
}

enum ServerProcessRank: String {
    case cpu
    case memory

    static let preferenceKey = "serverProcessRank"

    func sorted(_ processes: [VPSProcess]) -> [VPSProcess] {
        processes.sorted { lhs, rhs in
            switch self {
            case .cpu:
                let left = lhs.cpuPercent.isFinite && lhs.cpuPercent >= 0 ? lhs.cpuPercent : -1
                let right = rhs.cpuPercent.isFinite && rhs.cpuPercent >= 0 ? rhs.cpuPercent : -1
                if left != right { return left > right }
            case .memory:
                let left = max(-1, lhs.memoryBytes ?? -1)
                let right = max(-1, rhs.memoryBytes ?? -1)
                if left != right { return left > right }
            }
            return lhs.id < rhs.id
        }
    }
}
