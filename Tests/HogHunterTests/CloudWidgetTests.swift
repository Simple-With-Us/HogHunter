import AppKit
import SwiftUI
import WidgetKit
import XCTest
@testable import HogHunter

@MainActor
final class CloudWidgetTests: XCTestCase {
    // HH-294: without a provisioning profile the sandboxed Mac widget can only
    // open a group named for the signing team, and the app must claim the same one.
    func testMacWidgetGroupIsTeamPrefixedAndClaimedByAppAndWidget() throws {
        XCTAssertTrue(CloudWidgetCache.suite.hasPrefix("CC8UTF7ATG."))
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        try XCTSkipIf(root.resolvingSymlinksInPath().path.hasPrefix("/Volumes/"),
                      "reading the repository from a removable volume can raise a permission prompt")
        for path in ["HogHunter.entitlements", "macos/Widgets/CloudWidgets.entitlements"] {
            let data = try Data(contentsOf: root.appendingPathComponent(path))
            let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
            let groups = try XCTUnwrap(plist["com.apple.security.application-groups"] as? [String])
            XCTAssertTrue(groups.contains(CloudWidgetCache.suite), path)
        }
        // The test bundle is macOS only, so pin the iOS branch from source.
        let source = try String(contentsOf: root.appendingPathComponent("Sources/Companion/CloudWidgetCache.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("""
            #else
                static let suite = "group.com.simplewithus.hoghunter"
                #endif
            """))
    }

    func testWidgetCacheOnlyContainsDisplayFields() throws {
        let entry = CloudWidgetEntry.preview(.now, single: false)
        let data = try JSONEncoder().encode(entry.hosts)
        let decoded = try JSONDecoder().decode([CloudWidgetHost].self, from: data)
        XCTAssertEqual(decoded, entry.hosts)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let permitted = Set(["id", "name", "sampledAt", "cpu", "memory", "disk", "state", "validUntil"])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys).isSubset(of: permitted) })
        XCTAssertEqual(decoded.filter(\.isBuiltIn).map(\.id), [CloudWidgetHost.macRole, CloudWidgetHost.serverRole])
        XCTAssertEqual(decoded[0].state(at: entry.date), .current)
        XCTAssertEqual(decoded[0].state(at: entry.date.addingTimeInterval(180)), .stale)
    }

    func testPairedServerAppearsOnlyInThePermittedWidgetProjection() throws {
        let now = Date()
        let pulse = CompanionPulse(cpuPercent: 15, cpuText: "15%", cpuCaption: "Fixture", cpuSeverity: "calm",
            memoryPercent: 50, memoryText: "50%", memoryCaption: "Fixture", swapText: nil,
            pressureText: nil, pressureSeverity: "calm")
        var snapshot = CompanionSnapshot(version: 1, hostName: "private.fixture.ts.net", sampledAt: now,
            hasBaseline: true, window: "Now", grouping: "Apps", cpuScale: "Per Machine", pulse: pulse, rows: [],
            remoteServerStatusAllowed: true)
        XCTAssertEqual(CloudWidgetPairedAdapter.hosts(from: snapshot, now: now).map(\.id), [CloudWidgetHost.macRole])
        snapshot.server = CompanionServerStatus(state: "ok", host: "private-server.fixture.ts.net", generatedAt: now,
                                                cpu: CompanionServerCPU(percent: 56))
        let hosts = CloudWidgetPairedAdapter.hosts(from: snapshot, now: now)
        XCTAssertEqual(hosts.map(\.id), [CloudWidgetHost.macRole, CloudWidgetHost.serverRole])
        XCTAssertEqual(hosts[1].cpu, 56)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(hosts), as: UTF8.self).contains("private"))
        snapshot.remoteServerStatusAllowed = false
        XCTAssertEqual(CloudWidgetPairedAdapter.hosts(from: snapshot, now: now).map(\.id), [CloudWidgetHost.macRole])
    }

    func testPairingReplacementWithIdenticalRolesWritesAndReloadsImmediately() throws {
        let suite = "hh.widget-pairing.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var persisted: [CloudWidgetHost] = []
        var reloads = 0
        var rewrites = 0
        let sink = CloudResourceStore.WidgetSink(read: { persisted }, write: { hosts, force in
            guard force || hosts != persisted else { return false }
            persisted = hosts
            if force { rewrites += 1 }
            return true
        }, reload: { reloads += 1 })
        let store = CloudResourceStore(defaults: defaults, widgetSink: sink)
        let now = Date()
        func hosts(at sample: Date, cpu: Int) -> [CloudWidgetHost] {
            [CloudWidgetHost(id: CloudWidgetHost.macRole, name: "Paired Mac", sampledAt: sample,
                             cpu: cpu, memory: 30, disk: 20, state: .current),
             CloudWidgetHost(id: CloudWidgetHost.serverRole, name: "Paired Server", sampledAt: sample,
                             cpu: cpu, memory: 20, disk: nil, state: .current)]
        }
        store.setBuiltInHosts(hosts(at: now, cpu: 12), now: now)
        let next = now.addingTimeInterval(1)
        let newPair = hosts(at: next, cpu: 84)
        store.setBuiltInHosts(newPair, now: next)
        XCTAssertEqual(persisted.map(\.cpu), [12, 12], "Ordinary updates obey the write budget")
        XCTAssertEqual(reloads, 1)
        store.setBuiltInHosts(newPair, replacingConnection: true, now: next)
        XCTAssertEqual(persisted, newPair, "Replacing a pairing purges prior readings even within the budget")
        XCTAssertEqual(reloads, 2)
        XCTAssertEqual(rewrites, 1)
    }

    func testRenderSingleAndMultiHostAtWidgetSizes() throws {
        try render(.systemSmall, size: CGSize(width: 160, height: 160), single: true, name: "cloud-widget-small")
        try render(.systemMedium, size: CGSize(width: 330, height: 160), single: true, name: "cloud-widget-single-medium")
        try render(.systemLarge, size: CGSize(width: 330, height: 330), single: false, name: "cloud-widget-all-large")
    }

    private func render(_ family: WidgetFamily, size: CGSize, single: Bool, name: String) throws {
        let content = CloudResourceWidgetView(entry: .preview(.now, single: single, overflow: !single), single: single, previewFamily: family)
            .padding(12)
            .frame(width: size.width, height: size.height)
            .background(.regularMaterial)
        let host = NSHostingView(rootView: content)
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let bytes = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        guard let folder = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"], !folder.isEmpty else { return }
        let output = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try bytes.write(to: output.appendingPathComponent("\(name).png"))
    }
}
