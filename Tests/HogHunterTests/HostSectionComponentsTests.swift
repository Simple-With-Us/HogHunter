import AppKit
import SwiftUI
import XCTest

@testable import HogHunter

/// The pieces both host pages share (HH-252): one disk scheme, one set of
/// waiting words, and tiles that render on either host.
final class HostSectionComponentsTests: XCTestCase {

    /// A server disk bar uses `Severity.forDisk` (75% and 90%), the
    /// thresholds the server's flagged issues and the phone's server device
    /// bars use, so a 77% server disk is amber on the Mac as on the phone.
    func testServerDiskTintUsesTheServersOwnThresholds() {
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.77, host: .server), .elevated,
                       "a 77% server disk was blue on the Mac and amber on the phone")
        XCTAssertEqual(HHDiskTint.severity(usedFraction: 0.77, host: .mac), .calm,
                       "a Mac disk keeps its 85% threshold")
        for fraction in [0.0, 0.74, 0.75, 0.77, 0.89, 0.9, 0.97, 1.2] {
            XCTAssertEqual(HHDiskTint.severity(usedFraction: fraction, host: .server), Severity.forDisk(fraction),
                           "server bars follow Severity.forDisk at \(fraction)")
        }
        XCTAssertEqual(HHDiskTint.severity(usedFraction: .nan, host: .server), .calm)
        XCTAssertEqual(HHDiskTint.color(usedFraction: 0.77, host: .server), Severity.elevated.color,
                       "one palette on both hosts")
    }

    /// Every Mac disk bar uses the mounted-drive thresholds (85% and 95%),
    /// the ones the Mac's flagged issues use, on the dashboard palette.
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

    /// Opening Drives keeps only a running clean's own cleaner sub-tab.  A
    /// clean the iPhone started sets the same progress, but Apps and Drives
    /// share one Storage view, so switching between them never unmounts it.
    func testOpeningDrivesKeepsOnlyARunningCleansOwnSubTab() {
        typealias Tab = HogHunterPanel.StorageSubTab
        XCTAssertEqual(HogHunterPanel.subTabOpeningDrives(from: .clean, isCleaning: true), Tab.clean)
        XCTAssertEqual(HogHunterPanel.subTabOpeningDrives(from: .clean, isCleaning: false), Tab.drives)
        XCTAssertEqual(HogHunterPanel.subTabOpeningDrives(from: .apps, isCleaning: true), Tab.drives,
                       "a phone-started clean must not block Drives from Installed Apps")
        XCTAssertEqual(HogHunterPanel.subTabOpeningDrives(from: .apps, isCleaning: false), Tab.drives)
        XCTAssertEqual(HogHunterPanel.subTabOpeningDrives(from: .drives, isCleaning: true), Tab.drives)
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
