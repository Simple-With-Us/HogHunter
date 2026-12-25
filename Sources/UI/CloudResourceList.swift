import SwiftUI

/// The direct list is intentionally independent of the phone's paired Mac model.
@MainActor
struct CloudResourceList: View {
    @ObservedObject var store: CloudResourceStore
    @State private var editor: Editor?

    private func percent(_ value: Int?) -> String { value.map { "\($0)%" } ?? "Unavailable" }

    private struct Editor: Identifiable {
        let id = UUID()
        var source: CloudResourceSource?
    }

    var body: some View {
        List {
            if !store.builtInHosts.isEmpty {
                ForEach(store.builtInHosts) { host in
                    Section(host.name) {
                        TimelineView(.periodic(from: .now, by: 15)) { context in
                            LabeledContent("Status", value: host.state(at: context.date).label)
                        }
                        LabeledContent("CPU", value: percent(host.cpu))
                        LabeledContent("Memory Used", value: percent(host.memory))
                        if host.disk != nil { LabeledContent("Disk Used", value: percent(host.disk)) }
                    }
                }
            }
            if store.sources.isEmpty {
                Section {
                    Label("No Cloud Devices", systemImage: "server.rack")
                        .font(.headline)
                    Text("Add a Windows or Linux machine with a Hog Hunter snapshot on your tailnet.")
                        .foregroundStyle(.secondary)
                }
            }
            ForEach(store.sources) { source in
                Section {
                    CloudResourceRows(reading: store.readings[source.id] ?? CloudResourceReading())
                } header: {
                    HStack {
                        Text(source.name)
                        Text(source.platform.rawValue).foregroundStyle(.secondary)
                        Spacer()
                        Button("Edit") { editor = Editor(source: source) }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Edit \(source.name)")
                    }
                }
            }
            Section {
                Button("Add Cloud Device", systemImage: "plus") { editor = Editor() }
                    .disabled(store.sources.count >= CloudResourceSource.limit)
                if !store.sources.isEmpty {
                    Button("Read Now", systemImage: "arrow.clockwise") { store.refresh() }
                }
            }
        }
        .sheet(item: $editor) { editor in
            CloudResourceEditor(store: store, source: editor.source)
        }
    }
}

private struct CloudResourceRows: View {
    let reading: CloudResourceReading

    var body: some View {
        TimelineView(.periodic(from: .now, by: 15)) { context in
            VStack(alignment: .leading, spacing: 5) {
                let status = reading.status(at: context.date)
                Text(status.rawValue).font(.callout.weight(.medium))
                if let sample = reading.sample {
                    HStack {
                        Text("Sampled")
                        Text(sample.generatedAt, style: .relative)
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
        }
        if let sample = reading.sample {
            LabeledContent("CPU", value: percent(sample.cpu.usagePercent))
            LabeledContent("Memory Used", value: capacity(sample.memory.usedBytes, sample.memory.totalBytes))
            ForEach(sample.disks) { disk in
                LabeledContent(disk.drive, value: capacity(disk.usedBytes, disk.totalBytes))
            }
            ForEach(sample.gpus) { gpu in
                LabeledContent(gpu.name, value: percent(gpu.usagePercent))
            }
        }
    }

    private func percent(_ value: Double?) -> String {
        value.map { ($0 / 100).formatted(.percent.precision(.fractionLength(0))) } ?? "Unavailable"
    }

    private func capacity(_ used: Int64, _ total: Int64) -> String {
        "\(ByteCountFormatter.string(fromByteCount: used, countStyle: .file)) / \(ByteCountFormatter.string(fromByteCount: total, countStyle: .file))"
    }
}

@MainActor
private struct CloudResourceEditor: View {
    @Environment(\.dismiss) private var dismiss
    let store: CloudResourceStore
    let source: CloudResourceSource?
    @State private var name: String
    @State private var platform: CloudResourcePlatform
    @State private var endpoint: String
    @State private var error: String?
    @State private var confirmingRemove = false

    init(store: CloudResourceStore, source: CloudResourceSource?) {
        self.store = store
        self.source = source
        _name = State(initialValue: source?.name ?? "")
        _platform = State(initialValue: source?.platform ?? .windows)
        _endpoint = State(initialValue: source?.endpoint.absoluteString ?? "")
    }

    var body: some View {
        Form {
            TextField("Device Name", text: $name)
            Picker("Operating System", selection: $platform) {
                ForEach(CloudResourcePlatform.allCases, id: \.self) { platform in
                    Text(platform.rawValue).tag(platform)
                }
            }
            TextField("Tailnet HTTPS Snapshot URL", text: $endpoint)
                .autocorrectionDisabled()
            Text("Use an existing Tailscale Serve snapshot. Hog Hunter does not change access to the machine.")
                .foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red) }
            HStack {
                Button("Cancel", role: .cancel) { dismiss() }.buttonStyle(.borderless)
                Spacer()
                Button("Save") { save() }.buttonStyle(.borderedProminent)
            }
            if source != nil {
                Button("Remove Device", role: .destructive) { confirmingRemove = true }
            }
        }
        .padding()
        .confirmationDialog("Remove this device?", isPresented: $confirmingRemove, titleVisibility: .visible) {
            if let source {
                Button("Remove Device", role: .destructive) {
                    do { try store.remove(source.id); dismiss() }
                    catch { self.error = "Could not remove the device." }
                }
            }
        }
    }

    private func save() {
        do {
            try store.save(CloudResourceSource(id: source?.id ?? UUID(), name: name, platform: platform, endpoint: endpoint))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
