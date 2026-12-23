import AppKit
import SwiftUI
import WidgetKit
import XCTest
@testable import HogHunter

@MainActor
final class CloudWidgetTests: XCTestCase {
    func testWidgetCacheOnlyContainsDisplayFields() throws {
        let entry = CloudWidgetEntry.preview(.now, single: false)
        let data = try JSONEncoder().encode(entry.hosts)
        let decoded = try JSONDecoder().decode([CloudWidgetHost].self, from: data)
        XCTAssertEqual(decoded, entry.hosts)
        let rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
        let permitted = Set(["id", "name", "sampledAt", "cpu", "memory", "disk", "state"])
        XCTAssertTrue(rows.allSatisfy { Set($0.keys).isSubset(of: permitted) })
        XCTAssertEqual(decoded[0].state(at: entry.date), .current)
        XCTAssertEqual(decoded[0].state(at: entry.date.addingTimeInterval(180)), .stale)
    }

    func testRenderSingleAndMultiHostAtWidgetSizes() throws {
        try render(.systemSmall, size: CGSize(width: 160, height: 160), single: true, name: "cloud-widget-small")
        try render(.systemMedium, size: CGSize(width: 330, height: 160), single: true, name: "cloud-widget-single-medium")
        try render(.systemLarge, size: CGSize(width: 330, height: 330), single: false, name: "cloud-widget-all-large")
    }

    private func render(_ family: WidgetFamily, size: CGSize, single: Bool, name: String) throws {
        let content = CloudResourceWidgetView(entry: .preview(.now, single: single), single: single, previewFamily: family)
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
