import XCTest

@testable import HogHunter

/// The phone's Tame confirmation must promise only what the Mac
/// will do.  The Mac's saved strength travels in the snapshot as
/// data — the adjustment and the class flag — and the confirmation's
/// technical line is rendered from that data.  These tests pin the
/// rendering for the strengths whose claims differ (Gentle carries
/// no class claim; Strong carries both numbers), pin the summary to
/// the saved strength it is built from, and pin the unknown case:
/// a snapshot with no summary — an older Mac — yields no technical
/// line at all, so the confirmation claims nothing it does not know.
final class CompanionTameSummaryTests: XCTestCase {
    func testGentleCarriesNoBackgroundClaim() {
        let summary = CompanionTameSummary(adjustment: 10, backgroundScheduling: false)
        XCTAssertEqual(
            summary.technicalDetail,
            "CPU scheduling adjustment: +10 (lower priority)."
        )
    }

    func testModerateCarriesNoBackgroundClaim() {
        let summary = CompanionTameSummary(adjustment: 20, backgroundScheduling: false)
        XCTAssertEqual(
            summary.technicalDetail,
            "CPU scheduling adjustment: +20 (lower priority)."
        )
    }

    func testStrongCarriesTheBackgroundClaim() {
        let summary = CompanionTameSummary(adjustment: 20, backgroundScheduling: true)
        XCTAssertEqual(
            summary.technicalDetail,
            "CPU scheduling adjustment: +20 (lower priority) · macOS background scheduling."
        )
    }

    /// The summary the Mac sends is built from the saved strength
    /// itself — the same value the tame handler applies — so the two
    /// cannot disagree.
    func testTheSummaryIsBuiltFromTheSavedStrength() {
        for strength in ProcessControl.TameStrength.allCases {
            let summary = HogStore.companionTameSummary(for: strength)
            XCTAssertEqual(summary.adjustment, strength.requestedValue, "\(strength)")
            XCTAssertEqual(
                summary.backgroundScheduling, strength.usesBackgroundScheduling, "\(strength)"
            )
            XCTAssertEqual(summary.technicalDetail, strength.technicalDetail, "\(strength)")
        }
    }

    /// The unknown case:  a snapshot that carries no summary — what
    /// an older Mac sends — decodes with no summary and yields no
    /// confirmation detail, before and after the round trip the
    /// phone's decode makes.
    func testAnOlderMacsSnapshotYieldsNoConfirmationDetail() throws {
        let snapshot = Self.makeSnapshot()
        XCTAssertNil(snapshot.macTame)
        XCTAssertNil(snapshot.tameConfirmationDetail)

        let roundTrip = try CompanionJSON.decode(try CompanionJSON.encode(snapshot))
        XCTAssertNil(roundTrip.macTame)
        XCTAssertNil(roundTrip.tameConfirmationDetail)
    }

    /// And when the summary is there, it survives the same round
    /// trip with its detail intact.
    func testASentSummarySurvivesTheRoundTrip() throws {
        var snapshot = Self.makeSnapshot()
        snapshot.macTame = HogStore.companionTameSummary(for: .gentle)
        let roundTrip = try CompanionJSON.decode(try CompanionJSON.encode(snapshot))
        XCTAssertEqual(
            roundTrip.tameConfirmationDetail,
            "CPU scheduling adjustment: +10 (lower priority)."
        )
    }

    private static func makeSnapshot() -> CompanionSnapshot {
        let pulse = MachinePulse(
            cpuPercent: 40,
            coreCount: 4,
            visibleCpuPercent: 40,
            readableProcessCount: 2,
            unreadableProcessCount: 0,
            memoryUsedBytes: 8_589_934_592,
            appMemoryBytes: 0,
            wiredBytes: 0,
            compressedBytes: 0,
            cachedFilesBytes: 0,
            totalMemoryBytes: 17_179_869_184,
            swapUsedBytes: 0,
            swapTotalBytes: 0,
            swapInBytesPerSec: 0,
            swapOutBytesPerSec: 0,
            pressure: .critical,
            thermalState: .nominal,
            sampledAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        return CompanionSnapshotBuilder.make(
            hostName: "Studio",
            sampledAt: pulse.sampledAt,
            hasBaseline: true,
            window: .now,
            grouping: .apps,
            scale: .perCore,
            pulse: pulse,
            rows: []
        )
    }
}
