import AppKit
import SwiftUI
import XCTest
@testable import HogHunter

/// The CPU history chart style (HH-252).  The stored strings are what
/// UserDefaults already holds, so only the labels Settings shows may change.
@MainActor
final class CpuHistoryChartTests: XCTestCase {
    func testChartStyleKeepsItsStoredValuesAndDefaultsToTheLine() {
        XCTAssertEqual(DashboardCpuChartStyle.preferenceKey, "dashboardCpuChartStyle")
        XCTAssertEqual(DashboardCpuChartStyle.historyBars.rawValue, "History Bars")
        XCTAssertEqual(DashboardCpuChartStyle.line.rawValue, "Line")
        XCTAssertEqual(DashboardCpuChartStyle.defaultStyle, .line)
        XCTAssertEqual(DashboardCpuChartStyle.allCases, [.historyBars, .line], "Bars first, as in Menu Bar Shows")
        XCTAssertEqual(DashboardCpuChartStyle.historyBars.displayLabel, "History Bars")
        XCTAssertEqual(DashboardCpuChartStyle.line.displayLabel, "History Line")

        XCTAssertEqual(DashboardCpuChartStyle.resolved(stored: "History Bars"), .historyBars)
        XCTAssertEqual(DashboardCpuChartStyle.resolved(stored: "Line"), .line)
        XCTAssertEqual(DashboardCpuChartStyle.resolved(stored: nil), .line)
        XCTAssertEqual(DashboardCpuChartStyle.resolved(stored: "Sparkline"), .line)
    }

    func testMenuBarModesKeepTheirStoredValuesAndShowShorterLabels() {
        XCTAssertEqual(MenuBarLabelMode.allCases.map(\.rawValue),
                       ["History Bars & %", "Machine CPU", "Top Hog", "Live Sparkline"],
                       "allCases is what the companion settings route matches against")
        XCTAssertEqual(MenuBarLabelMode.pickerOrder, [.historyBars, .sparkline, .machinePercent, .topHogName])
        XCTAssertEqual(Set(MenuBarLabelMode.pickerOrder), Set(MenuBarLabelMode.allCases))
        XCTAssertEqual(MenuBarLabelMode.pickerOrder.map(\.displayLabel),
                       ["History Bars", "Live Sparkline", "Machine CPU %", "Top Hog"])
    }

    func testTheIPhoneShowsTheMenuBarModesInTheMacsWordsAndOrder() {
        // The phone's picker lists the Mac's picker order, in the Mac's words,
        // while the route keeps matching the stored values.
        XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModeDisplayOrder,
                       MenuBarLabelMode.pickerOrder.map(\.rawValue))
        XCTAssertEqual(Set(CompanionSettingsLimits.menuBarLabelModeDisplayOrder),
                       Set(CompanionSettingsLimits.menuBarLabelModes))
        XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModes, MenuBarLabelMode.allCases.map(\.rawValue))
        for mode in MenuBarLabelMode.allCases {
            XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModeTitle(mode.rawValue), mode.displayLabel)
        }
        XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModeTitle("History Bars & %"), "History Bars")
        XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModeTitle("Machine CPU"), "Machine CPU %")
        XCTAssertEqual(CompanionSettingsLimits.menuBarLabelModeTitle("Something Newer"), "Something Newer",
                       "A mode this build does not know is shown as it came")
    }

    func testBothStylesSpeakTheLatestReading() {
        XCTAssertEqual(CpuHistoryChartCopy.accessibilityValue([nil, 12, 47.6, nil]), "Last reading 48%")
        XCTAssertEqual(CpuHistoryChartCopy.accessibilityValue([nil, nil]), "No readings")
        XCTAssertTrue(CpuHistoryChartCopy.help.contains("\u{00A0} "), "Sentence gaps are U+00A0 plus a space")
    }

    func testBothStylesRenderAtTheSameSizeAndLookDifferent() throws {
        let history = filledHistory()
        XCTAssertEqual(history.bars(at: Date()).compactMap { $0 }.count, CpuMinuteHistory.count)
        let suite = "hh252-chart-\(UUID().uuidString)"
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }

        let size = CGSize(width: 220, height: 30)
        var images: [DashboardCpuChartStyle: Data] = [:]
        for style in DashboardCpuChartStyle.allCases {
            let host = NSHostingView(rootView: CpuHistoryChartView(history: history, height: 30, style: style)
                .frame(width: size.width).defaultAppStorage(preferences))
            host.appearance = NSAppearance(named: .aqua)
            XCTAssertEqual(host.fittingSize.height, 30, accuracy: 1, "\(style) must keep the column height")
            images[style] = try png(of: host, size: size)
            try save(images[style], name: "hh252-cpu-chart-\(style == .line ? "line" : "bars")")
        }
        XCTAssertNotEqual(images[.line], images[.historyBars], "The two styles must draw differently")
        XCTAssertNil(preferences.object(forKey: DashboardCpuChartStyle.preferenceKey),
                     "Drawing a chart never writes the preference")
    }

    // MARK: - Helpers

    private func filledHistory() -> CpuMinuteHistory {
        var history = CpuMinuteHistory()
        let now = Date()
        for index in 0..<CpuMinuteHistory.count {
            let minutesAgo = Double(CpuMinuteHistory.count - 1 - index)
            history.record(percent: Double(20 + (index * 17) % 70), at: now.addingTimeInterval(-minutesAgo * 60))
        }
        return history
    }

    private func png<V: View>(of host: NSHostingView<V>, size: CGSize) throws -> Data {
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        host.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        window.contentView = nil
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func save(_ data: Data?, name: String) throws {
        let directory = ProcessInfo.processInfo.environment["HOGHUNTER_RENDER_DIR"]
            ?? FileManager.default.temporaryDirectory.appendingPathComponent("hh165-render").path
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try XCTUnwrap(data).write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".png"))
    }
}
