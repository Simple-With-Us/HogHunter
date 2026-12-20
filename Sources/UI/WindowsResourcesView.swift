import AppKit
import SwiftUI

struct WindowsResourcesPage: View {
    @ObservedObject var store: WindowsResourceStore
    var compact = false
    @State private var consumer = UUID()
    @State private var editing = false
    @State private var draft = ""
    @State private var draftName = ""
    @State private var configurationError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if !compact {
                HStack {
                    if store.endpoint != nil {
                        Button("Read Now") { store.readNow() }
                            .disabled(store.isLoading)
                        Button("Float Window", systemImage: "pip.enter") {
                            WindowsResourcesFloat.shared.show(store: store)
                        }
                    }
                    Spacer(minLength: 4)
                    if store.endpoint != nil {
                        Button(editing ? "Cancel" : "Change Source") {
                            draft = store.endpoint?.absoluteString ?? ""
                            draftName = store.displayName ?? ""
                            configurationError = nil
                            editing.toggle()
                        }
                    }
                }
                if editing || store.endpoint == nil { setup }
            }
            if let snapshot = store.snapshot {
                TimelineView(.periodic(from: .now, by: 15)) { timeline in
                    WindowsResourcesCard(snapshot: snapshot, now: timeline.date, compact: compact, displayName: store.displayName)
                }
            } else if store.endpoint != nil {
                Text(store.isLoading ? "Reading Windows Resources…" : "Waiting for a Windows Snapshot.")
                    .foregroundStyle(.secondary)
            } else if compact {
                Text("Set Up a Snapshot Source in Dashboard › Windows Resources.")
                    .foregroundStyle(.secondary)
            }
            if let error = store.error {
                Label(error, systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onAppear { store.start(for: consumer) }
        .onDisappear { store.stop(for: consumer) }
    }

    private var setup: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("Snapshot Source").font(.headline)
            Text("Install the Windows collector, then paste its full Tailscale Serve HTTPS URL.")
                .font(.callout)
                .foregroundStyle(.secondary)
            HStack {
                TextField("Snapshot URL", text: $draft, prompt: Text("https://<node>.<tailnet>.ts.net:10443/hoghunter/resources.json"))
                    .accessibilityLabel("Snapshot URL")
                    .onSubmit {
                        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { saveSource(draft) }
                    }
                Button(store.endpoint == nil ? "Connect" : "Save") { saveSource(draft) }
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if store.endpoint != nil { Button("Remove") { saveSource("") } }
            }
            HStack {
                Text("Display Name").font(.callout)
                TextField("Display Name", text: $draftName, prompt: Text("Use Windows Host Name"))
                    .accessibilityLabel("Display Name")
                    .onSubmit {
                        if !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { saveSource(draft) }
                    }
            }
            if let configurationError {
                Text(configurationError).font(.caption).foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hhCard(.regular)
    }

    private func saveSource(_ value: String) {
        do {
            try store.configure(value)
            store.setDisplayName(store.endpoint == nil ? "" : draftName)
            editing = false
            configurationError = nil
            draft = store.endpoint?.absoluteString ?? ""
            draftName = store.displayName ?? ""
        } catch {
            configurationError = error.localizedDescription
        }
    }
}

struct WindowsResourcesCard: View {
    let snapshot: WindowsResourceSnapshot
    let now: Date
    let compact: Bool
    var displayName: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(displayName ?? snapshot.host).font(.headline)
                    .lineLimit(compact ? 2 : 1)
                    .accessibilityLabel(displayName ?? snapshot.host)
                Spacer(minLength: 4)
                let sampledAt = snapshot.generatedAt.formatted(date: .abbreviated, time: .shortened)
                Text(sampledAt)
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    .accessibilityLabel("Sampled At \(sampledAt)")
            }
            if snapshot.isStale(at: now) {
                Label("Stale Snapshot", systemImage: "clock.badge.exclamationmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
            }
            if !compact { Text(snapshot.os).font(.caption).foregroundStyle(.secondary) }
            metric("CPU", detail: compact ? nil : "\(snapshot.cpu.model) · \(snapshot.cpu.logicalProcessors) Logical Processors",
                   fraction: snapshot.cpu.usagePercent.map { $0 / 100 }, value: percent(snapshot.cpu.usagePercent))
            let memoryFraction = Double(snapshot.memory.usedBytes) / Double(snapshot.memory.totalBytes)
            metric("RAM", fraction: memoryFraction,
                   value: "\(memoryFraction.formatted(.percent.precision(.fractionLength(0)))) · \(storage(used: snapshot.memory.usedBytes, total: snapshot.memory.totalBytes))")
            if snapshot.disks.isEmpty {
                Text("No Fixed Drives Reported").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(snapshot.disks) { disk in
                metric("Disk \(disk.drive)", fraction: Double(disk.usedBytes) / Double(disk.totalBytes),
                       value: storage(used: disk.usedBytes, total: disk.totalBytes))
            }
            if snapshot.gpus.isEmpty {
                Text("No NVIDIA Readings Reported").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(snapshot.gpus) { gpu in
                Divider()
                metric(snapshot.gpus.count > 1 ? "GPU \(gpu.index)" : "GPU", detail: gpu.name,
                       fraction: gpu.usagePercent.map { $0 / 100 }, value: percent(gpu.usagePercent))
                metric("VRAM", fraction: vramFraction(gpu), value: storage(used: gpu.memoryUsedBytes, total: gpu.memoryTotalBytes))
                HStack(spacing: 10) {
                    statistic("Temperature", gpu.temperatureCelsius, unit: "°C")
                    statistic("Power", gpu.powerWatts, unit: "W")
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .hhCard(.regular)
    }

    private func metric(_ label: String, detail: String? = nil, fraction: Double?, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .firstTextBaseline) {
                Text(label).font(.subheadline.weight(.semibold))
                Spacer(minLength: 5)
                Text(value).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            if let fraction {
                ProgressView(value: fraction)
                    .controlSize(.small)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private func statistic(_ label: String, _ value: Double?, unit: String) -> some View {
        let reading = value.map { "\($0.formatted(.number.precision(.fractionLength(0)))) \(unit)" } ?? "Unavailable"
        return VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.caption2).foregroundStyle(.secondary)
            Text(reading).font(.caption.monospacedDigit())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func vramFraction(_ gpu: WindowsResourceSnapshot.GPU) -> Double? {
        guard let used = gpu.memoryUsedBytes, let total = gpu.memoryTotalBytes, total > 0 else { return nil }
        return Double(used) / Double(total)
    }

    private func percent(_ value: Double?) -> String {
        value.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "Unavailable"
    }

    private func storage(used: Int64?, total: Int64?) -> String {
        guard let total else { return "Unavailable" }
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        let capacity = formatter.string(fromByteCount: total)
        guard let used else { return "\(capacity) Total · Use Unavailable" }
        return "\(formatter.string(fromByteCount: used)) / \(capacity)"
    }
}

/// A nonactivating, always-on-top macOS utility window, not video PiP.
@MainActor
private final class WindowsResourcesFloat: NSObject, NSWindowDelegate {
    static let shared = WindowsResourcesFloat()
    private var panel: NSPanel?

    func show(store: WindowsResourceStore) {
        if let panel {
            panel.orderFrontRegardless()
            return
        }
        let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 310, height: 350),
                            styleMask: [.titled, .closable, .resizable, .utilityWindow, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.title = "Windows Resources"
        panel.isReleasedWhenClosed = false
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentMinSize = NSSize(width: 285, height: 230)
        panel.delegate = self
        panel.contentView = NSHostingView(rootView: ScrollView {
            WindowsResourcesPage(store: store, compact: true).padding(10)
        })
        panel.center()
        self.panel = panel
        panel.orderFrontRegardless()
    }

    func windowWillClose(_ notification: Notification) {
        if let closing = notification.object as? NSPanel, closing === panel {
            closing.contentView = nil
            panel = nil
        }
    }
}
