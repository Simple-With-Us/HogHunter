import XCTest

@testable import HogHunter

/// The phone's Tame confirmation names no strength (Jet, seq 651):
/// the Mac's handler rereads its saved setting when the command
/// arrives, and the setting can change between the phone's snapshot
/// and that moment, so a named strength — Gentle's +10, Strong's
/// +20 with the class — would be a promise the protocol cannot
/// keep.  The confirmation instead says the action uses the Mac's
/// current Tame setting.  These tests pin that:  the text carries
/// no numeric or class claim, and nothing a snapshot carries can
/// put one there — the unknown case (no strength sent) and the
/// stale case (a strength sent by an older build, since removed
/// from the protocol) produce the identical text.
final class CompanionTameConfirmationTests: XCTestCase {
    func testTheConfirmationNamesNoStrength() {
        let text = CompanionSnapshot.macTameConfirmation(appName: "Safari", hostName: "Studio")
        XCTAssertTrue(text.contains("Mac's current Tame setting"), text)
        XCTAssertTrue(text.contains("cannot raise its priority back"), text)
        XCTAssertFalse(text.contains("+"), text)
        XCTAssertFalse(text.contains("background scheduling"), text)
        XCTAssertFalse(text.contains("Gentle"), text)
        XCTAssertFalse(text.contains("Moderate"), text)
        XCTAssertFalse(text.contains("Strong"), text)
    }

    /// A snapshot that still carries a strength payload — what a
    /// Mac on the superseded build sent, Gentle and Strong alike —
    /// decodes cleanly (the field is simply no longer read), and
    /// the confirmation built from it is the same claim-free text
    /// as for a snapshot that carries nothing:  the changed-setting
    /// case and the unknown case are the same case.
    func testAStaleStrengthPayloadCannotPutAClaimInTheConfirmation() throws {
        let snapshot = Self.makeSnapshot()
        let expected = CompanionSnapshot.macTameConfirmation(
            appName: "Safari", hostName: snapshot.hostName
        )
        for payload in [
            ["adjustment": 10, "backgroundScheduling": false],
            ["adjustment": 20, "backgroundScheduling": true],
        ] {
            var object = try XCTUnwrap(
                JSONSerialization.jsonObject(with: try CompanionJSON.encode(snapshot)) as? [String: Any]
            )
            object["macTame"] = payload
            let decoded = try CompanionJSON.decode(
                try JSONSerialization.data(withJSONObject: object)
            )
            XCTAssertEqual(decoded.hostName, snapshot.hostName)
            XCTAssertEqual(
                CompanionSnapshot.macTameConfirmation(appName: "Safari", hostName: decoded.hostName),
                expected
            )
        }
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
