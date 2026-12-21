import XCTest
@testable import PM5Wire

final class PM5CoreTests: XCTestCase {
    func testRequestMatchesRRGDocumentedPing() throws {
        let request = try PM5Wire.request(command: PM5Wire.Command.ping, checksum: false)
        XCTAssertEqual(request.map { String(format: "%02x", $0) }.joined(),
                       "504d3361008009016133")
    }

    func testRequestCRCWireByteOrderMatchesRRGClient() throws {
        // RRG client/src/comms.c packs (lowCRC << 8) | highCRC
        // as a little-endian uint16_t, producing highCRC then lowCRC.
        let packet = try PM5Wire.request(command: PM5Wire.Command.ping)
        XCTAssertEqual(packet.map { String(format: "%02x", $0) }.joined(),
                       "504d33610080090129dd")
    }

    func testCRCAVector() {
        // CRC-A of NG ping preamble computed independently from reference algorithm.
        XCTAssertEqual(PM5Wire.crcA([0x50, 0x4D, 0x33, 0x61, 0, 0x80, 9, 1]), 0x29dd)
    }

    func testAcceptsRRGWireOrderedCRC() {
        var bytes: [UInt8] = [0x50, 0x4d, 0x33, 0x62, 0, 0x80, 0, 0, 9, 1]
        let crc = PM5Wire.crcA(bytes)
        bytes.append(UInt8(crc >> 8))
        bytes.append(UInt8(truncatingIfNeeded: crc))
        var decoder = PM5FrameDecoder()
        XCTAssertEqual(decoder.append(Data(bytes)).map(\.command), [PM5Wire.Command.ping])
        XCTAssertEqual(decoder.checksumFailures, 0)
    }

    func testResponseFragmentationAndConcatenation() {
        let response = Data([0x50,0x4d,0x33,0x62,0,0x80,0,0,9,1,0x62,0x33])
        var decoder = PM5FrameDecoder()
        XCTAssertTrue(decoder.append(response.prefix(3)).isEmpty)
        XCTAssertTrue(decoder.append(response.dropFirst(3).prefix(4)).isEmpty)
        let results = decoder.append(response.dropFirst(7) + response)
        XCTAssertEqual(results.count, 2)
        XCTAssertEqual(results[0].command, PM5Wire.Command.ping)
        XCTAssertEqual(results[0].status, 0)
    }

    func testRejectsBadChecksumAndResyncs() {
        let corrupt = Data([0x50,0x4d,0x33,0x62,0,0x80,0,0,9,1,0,0])
        let good = Data([0x50,0x4d,0x33,0x62,0,0x80,0,0,9,1,0x62,0x33])
        var decoder = PM5FrameDecoder()
        let result = decoder.append(corrupt + good)
        XCTAssertEqual(result.count, 1)
        XCTAssertGreaterThan(decoder.checksumFailures, 0)
    }

    func testParsesVersionAndTag() throws {
        var version = Data(PM5Wire.le32(0x1234) + PM5Wire.le32(373_000))
        let title = Array("Iceman PM5\0".utf8)
        version.append(contentsOf: PM5Wire.le32(UInt32(title.count)))
        version.append(contentsOf: title)
        let info = try PM5DeviceInfo(response: PM5Reply(command: PM5Wire.Command.version, status: 0, reason: 0, payload: version))
        XCTAssertEqual(info.version, "Iceman PM5")

        // select status, uid length, ATQA and SAK laid out per packed structures.
        var card = [UInt8](repeating: 0, count: 271) // card-select struct (10+1+2+1+1+256)
        card[0...6] = [0x04,0x11,0x22,0x33,0x44,0x55,0x66]
        card[10] = 7
        card[11] = 0x44
        card[12] = 0x00
        card[13] = 0x00
        card[14] = 0
        var p = Data(PM5Wire.le16(UInt16(card.count)))
        p.append(contentsOf: [2,0])
        p.append(contentsOf: card)
        let tag = ISO14443ATag(response: PM5Reply(command: PM5Wire.Command.iso14aReader, status: 0, reason: 0, payload: p))
        XCTAssertEqual(tag?.uid, "04112233445566")
        XCTAssertEqual(tag?.atqa, "4400")
        XCTAssertEqual(tag?.sak, "00")
    }

    func testSelectPayloadHasCorrectLayout() throws {
        // Byte-identical to the removed PM5Operations.selectISO14443A() builder
        // (verified 01020200000000000000000000000000 before deletion).
        let bytes = try PM5TypeA.select()
        XCTAssertEqual(bytes.count, 16)
        XCTAssertEqual(PM5Wire.word32(bytes, at: 0), 0x20201)
        XCTAssertEqual(Array(bytes.dropFirst(4)), [UInt8](repeating: 0, count: 12))
    }
}
