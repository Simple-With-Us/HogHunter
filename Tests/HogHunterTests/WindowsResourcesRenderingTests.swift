import AppKit
import SwiftUI
import XCTest
@testable import HogHunter

@MainActor
final class WindowsResourcesRenderingTests: XCTestCase {
    func testDisplayNamePersistsLocallyAndClearsToHostFallback() throws {
        let suite = "hh.windows-resource-name.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = WindowsResourceStore(defaults: defaults)
        XCTAssertNil(store.displayName)
        try store.configure("https://windows.fixture.ts.net:10443/hoghunter/resources.json")
        let endpoint = store.endpoint
        store.setDisplayName("  Rendering Workstation  ")
        XCTAssertEqual(store.displayName, "Rendering Workstation")
        let reopened = WindowsResourceStore(defaults: defaults)
        XCTAssertEqual(reopened.displayName, "Rendering Workstation")
        XCTAssertEqual(reopened.endpoint, endpoint)
        reopened.setDisplayName("  \t\n  ")
        XCTAssertNil(WindowsResourceStore(defaults: defaults).displayName)
        XCTAssertEqual(reopened.endpoint, endpoint)
    }

    func testResourceCardFitsDashboardAndFloatingPanel() throws {
        let date = WindowsResourceSnapshotTests.fixtureDate
        let data = Data(WindowsResourceSnapshotTests.fixture.utf8)
        let snapshot = try WindowsResourceSnapshot.decode(data, now: date)
        let dashboardWidth = HogHunterPanel.dashboardMinimumWidth - 154 - 24 - 36
        try render(snapshot: snapshot, now: date, compact: false, width: dashboardWidth,
                   appearance: .aqua, filename: "windows-resources-dashboard.png")
        try render(snapshot: snapshot, now: date.addingTimeInterval(181), compact: true, width: 265,
                   appearance: .darkAqua, filename: "windows-resources-float-stale.png")
    }

    private func render(snapshot: WindowsResourceSnapshot, now: Date, compact: Bool, width: CGFloat,
                        appearance: NSAppearance.Name, filename: String) throws {
        let host = NSHostingView(rootView: WindowsResourcesCard(snapshot: snapshot, now: now, compact: compact,
                                                                 displayName: "Rendering Workstation")
            .frame(width: width, alignment: .leading)
            .background(Color(nsColor: .windowBackgroundColor)))
        let scheme = NSAppearance(named: appearance)
        host.appearance = scheme
        let fit = host.fittingSize
        XCTAssertLessThanOrEqual(fit.width, width + 1)
        XCTAssertGreaterThan(fit.height, 100)
        XCTAssertLessThan(fit.height, 450)
        host.frame = CGRect(x: 0, y: 0, width: width, height: ceil(fit.height))
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.appearance = scheme
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        guard let folder = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"], !folder.isEmpty else { return }
        let output = URL(fileURLWithPath: folder)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try data.write(to: output.appendingPathComponent(filename))
    }
}
