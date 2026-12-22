import Foundation
import XCTest
@testable import PM5Wire

final class PM5NDEFValidationTests: XCTestCase {
    func testSingleRecordEncodingAndPayloadBoundaries() throws {
        for uri in ["https://www.example.com/a", "custom:asset/3"] {
            let message = try PM5NDEF.encodeMessage(.uri(uri))
            XCTAssertEqual(message[4], uri.hasPrefix("https:") ? 2 : 0)
            XCTAssertEqual(try PM5NDEF.parseMessage(message).map(\.value), [uri])
        }
        for count in [4, 252, 253, 2048] {
            let text = String(repeating: "a", count: count)
            let message = try PM5NDEF.encodeMessage(.text(text))
            XCTAssertEqual(message.first, count <= 252 ? 0xD1 : 0xC1)
            XCTAssertEqual(try PM5NDEF.parseMessage(message).map(\.value), [text])
        }
        XCTAssertThrowsError(try PM5NDEF.encodeMessage(.uri("")))
        XCTAssertThrowsError(try PM5NDEF.encodeMessage(.text(String(repeating: "é", count: 1025))))
    }

    func testPreservesLeadingControlTLVsAndChecksLengthAndCapacity() throws {
        // Physical bytes 480..<482 hold 12 lock bits, followed by two reserved bytes.
        let controls = Data([0, 1, 3, 0xF0, 0x0C, 0x35, 2, 3, 0xF2, 2, 0x05])
        let old = (Data([0xFF]) + controls + Data([3, 0, 0xFE])).dropFirst()
        for size in [254, 255] {
            let message = Data(repeating: 4, count: size)
            let header = size == 254 ? Data([3, 254]) : Data([3, 255, 0, 255])
            let expected = controls + header + message + Data([0xFE])
            let result = try PM5NDEF.encodeType2(message: message, existingUserMemory: old, capacity: expected.count)
            XCTAssertEqual(result, expected)
            let slicedResult = (Data([0xFF]) + result).dropFirst()
            XCTAssertEqual(PM5NDEF.type2LengthOffsets(in: slicedResult), size == 254 ? [12] : [13, 14])
            XCTAssertThrowsError(try PM5NDEF.encodeType2(message: message, existingUserMemory: old, capacity: expected.count - 1))
        }
        for invalid in [Data([1, 3, 0]), Data([2, 1, 0]), Data([0xFD, 1, 2])] {
            XCTAssertThrowsError(try PM5NDEF.encodeType2(message: Data([1]), existingUserMemory: invalid, capacity: 64))
        }
    }

    func testAllowsFactoryNTAG213LockBytesImmediatelyAfterTheWriteSpan() throws {
        let lock = Data([1, 3, 0xA0, 0x0C, 0x34]) // Physical bytes 160..<162.
        let old = lock + Data([0xFE])
        let message = Data(repeating: 0x41, count: 136)
        let result = try PM5NDEF.encodeType2(message: message, existingUserMemory: old, capacity: 144)
        XCTAssertEqual(result, lock + Data([3, 136]) + message + Data([0xFE]))
    }

    func testRejectsReservationsInTheMessageOrInPhysicalPagePadding() throws {
        // Page 4 starts at physical byte 16; the new nine-byte stream ends at byte 24.
        // A four-byte WRITE still reaches byte 27, even though 25...27 are only padding.
        for control in [Data([1, 3, 0x30, 12, 0x33]), Data([2, 3, 0x31, 1, 0x03])] {
            XCTAssertThrowsError(try PM5NDEF.encodeType2(message: Data([0x41]),
                                                        existingUserMemory: control + Data([0xFE]), capacity: 48)) {
                XCTAssertEqual($0 as? PM5FeatureError, .memoryAccessDenied)
            }
        }
        let safe = Data([2, 3, 0x34, 1, 0x03]) // Physical byte 28 is on the next page.
        XCTAssertEqual(try PM5NDEF.encodeType2(message: Data([0x41]), existingUserMemory: safe + Data([0xFE]), capacity: 48),
                       safe + Data([3, 1, 0x41, 0xFE]))
    }

    func testRejectsMalformedControlGeometry() {
        let invalidControls: [Data] = [
            Data([1, 3, 0xF8, 12, 0x33]), // Offset 8 is outside the stated eight-byte page.
            Data([2, 3, 0xA0, 1, 0x14]), // Reserved high nibble in a Memory Control TLV.
            Data([2, 3, 0x20, 1, 0x02]), // Points into the static area before page 4.
            Data([1, 3, 0xA0, 9, 0x34, 2, 3, 0xA1, 1, 0x04]), // Nine lock bits take two bytes; byte 161 is already reserved.
            Data([2, 3, 0xA0, 0, 0x04, 2, 3, 0xB0, 1, 0x04]), // Size 0 reserves 256 bytes, not zero.
        ]
        for controls in invalidControls {
            let old = (Data([0xFF]) + controls + Data([0xFE])).dropFirst()
            XCTAssertThrowsError(try PM5NDEF.encodeType2(message: Data([0x41]), existingUserMemory: old, capacity: 496))
        }
    }

    func testReclaimsTrailingNullTLVsWithoutMovingLeadingControls() throws {
        let controls = Data([0, 1, 3, 0xA0, 0x0C, 0x34, 0, 2, 3, 0xA2, 1, 0x04])
        let ndef = Data([3, 1, 0x41, 0xFE])
        for prefix in [Data(), controls] {
            let padding = Data(repeating: 0, count: 144 - prefix.count)
            let old = (Data([0xFF]) + prefix + padding).dropFirst()
            XCTAssertEqual(try PM5NDEF.encodeType2(message: Data([0x41]), existingUserMemory: old, capacity: 144), prefix + ndef)
        }

        // NULL TLVs are preserved when they precede an actual NDEF or Terminator TLV.
        let prefix = controls + Data([0, 0])
        for tail in [Data([3, 0, 0xFE]), Data([0xFE])] {
            XCTAssertEqual(try PM5NDEF.encodeType2(message: Data([0x41]), existingUserMemory: prefix + tail, capacity: 144),
                           prefix + ndef)
        }
    }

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
