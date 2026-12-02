import AppKit
import SwiftUI
import XCTest

@testable import HogHunter

/// The pieces both host pages share (HH-252): one disk scheme, one set of
/// waiting words, and tiles that render on either host.
final class HostSectionComponentsTests: XCTestCase {

    /// Every disk bar uses the mounted-drive thresholds (85% and 95%), the
    /// ones the flagged issues and the phone use, on the dashboard palette.
    func testDiskTintUsesTheMountedDriveThresholds() {
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.0), .calm)
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.80), .calm,
                       "80% used was amber on the Overview and green in Drives; it is calm everywhere now")
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.85), .elevated)
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.949), .elevated)
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.95), .hot)
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 1.2), .hot)
        XCTAssertEqual(HHDiskTint.severity(usedFraction: .nan), .calm)
        XCTAssertEqual(MountedDriveUsage(name: "D", path: "/Volumes/D", totalBytes: 100,
                                         availableBytes: 10).severity, .warning,
                       "the drive list's own threshold must stay the one the bars use")
    }

    /// One set of waiting words on both hosts.
    func testWaitingWordsAreShared() {
        XCTAssertEqual(HHReadingText.measuring, "Measuring…")
        XCTAssertEqual(HHReadingText.reading, "Reading the server…")
        XCTAssertEqual(HHReadingText.none, "No reading yet")
    }

    /// A tile and a compact column header draw at a third of the dashboard
    /// stage without asking for more width, with and without a reading.
    @MainActor
    func testTilesFitAThirdOfTheStage() {
        let width: CGFloat = 200
        let tiles = HStack(alignment: .top, spacing: 10) {
            HHMetricTile(title: "CPU", value: "489%", caption: "16 cores · Load 12.34") {
                Color.gray.frame(height: 30)
            }
            HHMetricTile(title: "Fleet Extra", value: nil, caption: "Free space unavailable") {
                HHBar(fraction: .nan, tint: HHDiskTint.color(usedFraction: 0.97))
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: width * 2 + 10)
        let host = NSHostingView(rootView: tiles)
        XCTAssertLessThanOrEqual(host.fittingSize.width, width * 2 + 11)
        XCTAssertGreaterThan(host.fittingSize.height, 40)

        let header = NSHostingView(rootView: HHHostColumnHeader(systemImage: "server.rack", title: "Server",
                                                                value: "31%", help: "Server: fixture") {
            HHStaleChip(help: "stale", size: 8)
        }.frame(width: width))
        XCTAssertLessThanOrEqual(header.fittingSize.width, width + 1)
    }
}
