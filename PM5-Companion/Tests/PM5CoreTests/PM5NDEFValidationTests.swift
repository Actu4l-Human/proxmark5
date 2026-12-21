import Foundation
import XCTest
@testable import PM5Wire

final class PM5NDEFValidationTests: XCTestCase {
    func testRequiresCompleteMessageBeginAndEnd() throws {
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0x91, 1, 1, 0x55, 0])))
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0x51, 1, 1, 0x55, 0])))
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD1, 1, 1, 0x55, 0, 0])))
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xB1, 1, 1, 0x55, 0])))
    }

    func testAcceptsMultipleRecordsAndRejectsSecondMessageBegin() throws {
        let first = Data([0x91, 1, 2, 0x55, 0x04, 0x61])
        let last = Data([0x51, 1, 2, 0x55, 0x03, 0x62])
        let result = try PM5NDEF.parseMessage(first + last)
        XCTAssertEqual(result.map(\.value), ["https://a", "http://b"])
        var malformed = last
        malformed[0] = 0xD1
        XCTAssertThrowsError(try PM5NDEF.parseMessage(first + malformed))
    }

    func testTextRecordLanguageBoundsAndUTF16() throws {
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD1, 1, 2, 0x54, 5, 0x65])))
        let utf16 = Data([0xD1, 1, 7, 0x54, 0x82, 0x65, 0x6E, 0xFE, 0xFF, 0x00, 0x41])
        XCTAssertEqual(try PM5NDEF.parseMessage(utf16).first?.value, "A")
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD1, 1, 2, 0x54, 0, 0xFF])))
    }

    func testURIRecognizesFullPrefixTableAndRejectsReservedCode() throws {
        XCTAssertEqual(try PM5NDEF.parseMessage(Data([0xD1, 1, 2, 0x55, 0x06, 0x61])).first?.value, "mailto:a")
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD1, 1, 1, 0x55, 0xFF])))
    }

    func testEmptyTLVIsValidButMessageWithReservedTNFIsNot() throws {
        XCTAssertEqual(try PM5NDEF.parseType2(Data([3, 0, 0xFE])), [])
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD7, 0, 0])))
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD0, 1, 0, 0x54])))
        XCTAssertThrowsError(try PM5NDEF.parseMessage(Data([0xD5, 1, 0, 0x54])))
    }
}
