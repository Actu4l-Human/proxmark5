import Foundation
import XCTest
@testable import PM5Wire

final class PM5WireRegressionTests: XCTestCase {
    func testRejectsReversedCRCThatPinnedClientRejects() {
        // Exact 0b9597e8f comms.c comparison: (first << 8) | second.
        var header = Data([0x50, 0x4d, 0x33, 0x62, 0, 0x80, 0, 0, 9, 1])
        let crc = PM5Wire.crcA(Array(header))
        header.append(contentsOf: PM5Wire.le16(crc))
        var decoder = PM5FrameDecoder()
        XCTAssertTrue(decoder.append(header).isEmpty)
        XCTAssertEqual(decoder.checksumFailures, 1)
    }

    func testOffsetReadersDoNotOverflowOnUntrustedIndex() {
        XCTAssertNil(PM5Wire.word16(Data(), at: Int.max))
        XCTAssertNil(PM5Wire.word32(Data([1]), at: Int.max))
    }

    func testDecoderRecoversAfterLargeNoiseAndPartialMagic() {
        let pong = Data([0x50, 0x4d, 0x33, 0x62, 0, 0x80, 0, 0, 9, 1, 0x62, 0x33])
        var decoder = PM5FrameDecoder()
        XCTAssertTrue(decoder.append(Data(repeating: 0xee, count: 200_000) + pong.prefix(3)).isEmpty)
        XCTAssertEqual(decoder.append(pong.dropFirst(3)).map(\.command), [PM5Wire.Command.ping])
        XCTAssertEqual(decoder.discardedBytes, 200_000)
    }

    func testCorruptLengthDoesNotStallNestedValidFrame() {
        // A header claiming a 4000-byte payload, truncated after 10 bytes,
        // followed by a complete valid frame inside the bogus span.
        var bogus = Data(PM5Wire.responseMagic)
        bogus.append(contentsOf: PM5Wire.le16(UInt16(4000) | 0x8000))
        bogus.append(contentsOf: [0, 0, 0x09, 0x01])
        let pong = Data([0x50, 0x4d, 0x33, 0x62, 0, 0x80, 0, 0, 9, 1, 0x62, 0x33])
        var decoder = PM5FrameDecoder()
        XCTAssertEqual(decoder.append(bogus + pong).map(\.command), [PM5Wire.Command.ping],
                       "A nested CRC-valid frame must decode without waiting for the bogus span")
        XCTAssertGreaterThan(decoder.discardedBytes, 0)
    }

    func testCapabilitiesMatchesPinnedPackedCStructure() throws {
        // Generated independently by compiling capabilities_t from the pinned
        // header with GCC; synthetic struct, NOT a physical device capture.
        let bytes = try PM5Hex.decode("0d00c201000000010081500110e00f001002")
        let reply = PM5Reply(command: PM5Command.capabilities, status: 0, reason: 0, payload: bytes)
        let caps = try PM5Capabilities(reply: reply)
        XCTAssertEqual(caps.version, 13)
        XCTAssertEqual(caps.baudrate, 115200)
        XCTAssertEqual(caps.bigBufferBytes, 65536)
        XCTAssertEqual(caps.maximumPayload, 4064)
        XCTAssertEqual(caps.emulatorBytes, 4096)
        XCTAssertTrue(caps.isPM5 && caps.hasBWM)
        XCTAssertTrue(caps.supports(PM5TypeA.reader))
        XCTAssertTrue(caps.supports(PM5Command.hf15Command))
        XCTAssertTrue(caps.supports(PM5Command.lfEM410xWatch))
    }

    func testCapabilitiesRejectsUnknownLayoutAndBadBounds() throws {
        var bytes = try PM5Hex.decode("0d00c201000000010081500110e00f001002")
        func parse(_ value: Data) throws -> PM5Capabilities {
            try PM5Capabilities(reply: PM5Reply(command: PM5Command.capabilities, status: 0, reason: 0, payload: value))
        }
        XCTAssertThrowsError(try parse(bytes.dropLast()))
        bytes[0] = 14
        XCTAssertThrowsError(try parse(bytes))
        bytes[0] = 13; bytes[13] = 0; bytes[14] = 0
        XCTAssertThrowsError(try parse(bytes))
    }
}
