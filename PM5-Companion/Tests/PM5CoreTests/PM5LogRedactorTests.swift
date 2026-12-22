import XCTest
@testable import PM5Wire
final class PM5LogRedactorTests: XCTestCase {
    func testClientOutputIdentifiersAreRedacted() {
        for (line, expected) in [
            ("UID(4): ab cd ef 12", "UID(4): [REDACTED]"),
            ("UID(7): 04 A1 B2 C3 D4 E5 80", "UID(7): [REDACTED]"),
            ("UID: 04A1B2C3D4E580", "UID: [REDACTED]"),
            ("EM410x ID 0F0368568B", "EM410x ID [REDACTED]"),
            ("ATQA: 00 44  SAK: 00", "ATQA: 00 44  SAK: 00")
        ] {
            XCTAssertEqual(PM5LogRedactor.sanitize(line), expected)
        }
    }

    func testRedactsPrivateIdentifiers() {
        let original = "UID 04AABBCCDDEEFF ATQA 0044 | EM410x tag 1122334455 | address 58:2A:BD:34:F1:82 | 192.168.1.7:18888"
        let clean = PM5LogRedactor.sanitize(original)
        for forbidden in ["04AABBCCDDEEFF", "1122334455", "58:2A:BD:34:F1:82", "192.168.1.7"] {
            XCTAssertFalse(clean.contains(forbidden), "Found unredacted: \(forbidden)")
        }
        XCTAssertTrue(clean.contains("ATQA 0044"))
        XCTAssertTrue(clean.contains("[PRIVATE IP]"))
    }
    func testPreservesDiagnosticDetails() {
        let original = "PM5 ping OK over Bluetooth; error status -4; battery 82%"
        XCTAssertEqual(PM5LogRedactor.sanitize(original), original)
    }

    func testFirmwareLFLineAndTagDerivedFilenamesAreRedacted() {
        let original = "EM TAG ID: 1122334455 - ( 123456789 )\nImported Type2-04AABBCCDDEEFF.bin\nUID: 04 AA BB CC DD EE FF\npassword: lab secret\npasskey=123456"
        let clean = PM5LogRedactor.sanitize(original)
        for secret in ["1122334455", "123456789", "04AABBCCDDEEFF", "04 AA BB CC DD EE FF", "lab secret", "123456"] {
            XCTAssertFalse(clean.contains(secret), clean)
        }
    }

    func testANSIColoredUIDDoesNotEvadeRedaction() {
        let clean = PM5LogRedactor.sanitize("UID \\u{001B}[32m04AABBCC\\u{001B}[0m".replacingOccurrences(of: "\\u{001B}", with: "\u{001B}"))
        XCTAssertFalse(clean.contains("04AABBCC"))
    }

    func testEM410xXLDecimalAliasIsFullyRedacted() {
        let original = "EM XL TAG ID: 0A1B2C3D4E5F60718293A4B - ( 00123_045_67891234 )"
        let clean = PM5LogRedactor.sanitize(original)
        XCTAssertTrue(clean.contains("EM XL TAG ID:"), clean)
        XCTAssertFalse(clean.contains("0A1B2C3D4E5F60718293A4B"), clean)
        XCTAssertFalse(clean.contains("67891234"), clean)
        XCTAssertFalse(clean.contains("00123"), clean)
    }

    func testMACAndCredentialKeywordPrefixesAreRedacted() {
        let clean = PM5LogRedactor.sanitize("MAC: 58:2A:BD:34:F1:82 and psk: hunter2 and key: abc123")
        XCTAssertFalse(clean.contains("58:2A:BD:34:F1:82"), clean)
        XCTAssertFalse(clean.contains("hunter2"), clean)
        XCTAssertFalse(clean.contains("abc123"), clean)
    }
}
