import XCTest
@testable import PM5Wire

final class PM5FirmwareIdentityTests: XCTestCase {
    // Synthetic OS labels, not observations from installed firmware.
    private let current = "OS......... Iceman/master/v4-test-gc1dc5df9e"
    private let previous = "OS......... Iceman/master/v4-test-g85287c5ae"

    func testReviewedRevisionsMatchUpdaterManifest() throws {
        var root = URL(fileURLWithPath: #filePath)
        for _ in 0..<4 { root.deleteLastPathComponent() }
        let url = root.appendingPathComponent("PM5-Updates/upstream.json")
        try XCTSkipUnless(FileManager.default.fileExists(atPath: url.path))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
        XCTAssertEqual(manifest?["app_reviewed_os"] as? [String], PM5Capabilities.reviewedRevisions)
    }

    func testBootromAndDiagnosticsHaveSeparateGates() {
        let boot = "Bootrom.... Iceman/master/v4-test-gc1dc5df9e-suspect"
        XCTAssertTrue(PM5Capabilities.reportsWirelessFlashBootrom(boot + "\n" + previous))
        XCTAssertFalse(PM5Capabilities.reportsWirelessFlashBootrom("Bootrom.... v4-gc966a5475-suspect\n" + current))
        XCTAssertFalse(PM5Capabilities.reportsWirelessFlashBootrom(current))
        XCTAssertFalse(PM5Capabilities.reportsWirelessFlashBootrom(boot + "\n" + boot))
        XCTAssertFalse(PM5Capabilities.reportsWirelessFlashBootrom(boot + "-DIRTY"))
        XCTAssertTrue(PM5Capabilities.reportsBWMInfoOS(current))
        XCTAssertFalse(PM5Capabilities.reportsBWMInfoOS(previous))
        XCTAssertTrue(PM5Capabilities.reviews(label: "test-gC1DC5DF9E"))
        XCTAssertFalse(PM5Capabilities.reviews(label: "test-gc1dc5df9e-unclean"))
    }

    func testBothReviewedOSRevisionsAreAcceptedIncludingSuspectLabel() {
        XCTAssertTrue(PM5Capabilities.reportsReviewedOS(current))
        XCTAssertTrue(PM5Capabilities.reportsReviewedOS(previous))
        XCTAssertTrue(PM5Capabilities.reportsReviewedOS(" [ ARM ]\n  \u{001B}[32m\(current)\u{001B}[0m\n"))
        // Upstream appends -suspect to every Makefile build.
        XCTAssertTrue(PM5Capabilities.reportsReviewedOS(current + "-suspect"))
        XCTAssertTrue(PM5Capabilities.reportsReviewedOS("  OS......... Iceman/master/v4.23346-1152-g85287c5ae-suspect 2026-11-28 10:00:00 0c475ac55"))
    }

    func testOnlyExactReviewedOSRevisionIsAccepted() {
        let rejected = [
            "OS......... Iceman/master/v4-test-g0b9597e8f",
            "Bootrom.... Iceman/master/v4-test-g85287c5ae",
            "Bootrom.... Iceman/master/v4-test-g85287c5ae\nOS......... Iceman/master/v4-test-g123456789",
            "OS......... Iceman/master/v4-test-g123456789",
            "OS......... Iceman/master/v4-test-g85287c5",
            "OS......... Iceman/master/85287c5ae",
            "OS......... Iceman/master/v4-test-xg85287c5ae",
            "\(current)f", "\(current)z", "\(current)-dirty", "\(current)-unclean",
            "\(current)-dirty-suspect", "\(current)-unclean-suspect",
            "OS......... Iceman/master/85287c5-suspect",
            "\(previous)f", "\(previous)-dirty", "\(current)\n\(previous)"
        ]
        for text in rejected { XCTAssertFalse(PM5Capabilities.reportsReviewedOS(text), text) }
    }
}
