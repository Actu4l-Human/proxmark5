import Foundation
import XCTest
@testable import PM5Wire

/// Fixtures follow RRG 0b9597e8f structs; these are protocol regressions, not RF captures.
final class PM5PinnedFirmwareTests: XCTestCase {
    private let uid = Data([0x88, 0x77, 0x66, 0x55, 0x44, 0x33, 0x04, 0xE0])

    private func reply(_ command: UInt16, _ payload: Data) -> PM5Reply {
        PM5Reply(command: command, status: 0, reason: 0, payload: payload)
    }

    private func typeVReply(_ data: Data) -> PM5Reply {
        reply(PM5Command.hf15Command, data + Data(PM5Wire.le16(PM5TypeV.crc(data))))
    }

    private func firstPages(size: UInt8 = 0x12, access: UInt8 = 0, version: UInt8 = 0x10,
                            locks: UInt16 = 0) -> Data {
        var data = Data(repeating: 0, count: 16)
        data[10] = UInt8(truncatingIfNeeded: locks)
        data[11] = UInt8(truncatingIfNeeded: locks >> 8)
        data.replaceSubrange(12..<16, with: [0xE1, version, size, access])
        return data
    }

    func testBLEUnknownFieldsDoNotBecomeSecurityClaims() throws {
        var data = Data(repeating: 0xFF, count: 90)
        data[1] = 1
        data.replaceSubrange(17..<33, with: Data(repeating: 0, count: 16))
        data[33] = 0
        let security = try PM5BLESecurity(reply: reply(PM5Command.bleSecurity, data))
        XCTAssertNil(security.enabled)
        XCTAssertNil(security.bondingRequired)
        XCTAssertEqual(security.state, 1)
        XCTAssertEqual(security.address, "Unknown")
        data[0] = 1
        data[2] = 0
        let known = try PM5BLESecurity(reply: reply(PM5Command.bleSecurity, data))
        XCTAssertEqual(known.enabled, true)
        XCTAssertEqual(known.bondingRequired, false)
        XCTAssertThrowsError(try PM5BLESecurity(reply: reply(PM5Command.bleSecurity, data.prefix(89))))
        data[33] = 9
        XCTAssertThrowsError(try PM5BLESecurity(reply: reply(PM5Command.bleSecurity, data)))
    }

    func testBatterySignedFieldsAndFixedStructLength() throws {
        var data = Data([1, 1])
        for word: UInt16 in [82, 3999, UInt16(bitPattern: -127), 400, 500, 500, UInt16(bitPattern: -55)] {
            data.append(contentsOf: PM5Wire.le16(word))
        }
        data.append(contentsOf: [0, 0, 100])
        let value = try PM5Battery(reply: reply(PM5Command.battery, data))
        XCTAssertEqual(value.currentMilliamps, -127)
        XCTAssertEqual(value.temperatureCelsius, -5.5)
        XCTAssertThrowsError(try PM5Battery(reply: reply(PM5Command.battery, data + Data([0]))))
    }

    func testSSIDLimitCountsUTF8Bytes() throws {
        XCTAssertNoThrow(try PM5BWMNetwork.start(ssid: String(repeating: "é", count: 16), password: ""))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: String(repeating: "é", count: 17), password: ""))
        XCTAssertThrowsError(try PM5BWMNetwork.start(ssid: String(repeating: "x", count: 33), password: ""))
    }

    func testISO15693SystemInfoMasksBlockSizeAndValidatesOptionLengths() throws {
        let data = Data([0, 0x04]) + uid + Data([0xFF, 0xE3])
        let info = try PM5TypeVSystemInfo(reply: typeVReply(data))
        XCTAssertEqual(info.blocks, 256)
        XCTAssertEqual(info.bytesPerBlock, 4)
        XCTAssertEqual(info.uidOnWire, uid)
        let allOptions = Data([0, 0x0F]) + uid + Data([0xA1, 0xA2, 7, 31, 0xA3])
        XCTAssertEqual(try PM5TypeVSystemInfo(reply: typeVReply(allOptions)).bytesPerBlock, 32)
        XCTAssertThrowsError(try PM5TypeVSystemInfo(reply: typeVReply(Data(allOptions.dropLast()))))
        XCTAssertThrowsError(try PM5TypeVSystemInfo(reply: typeVReply(Data([0, 0x14]) + uid + Data([1, 3]))))
    }

    func testISO15693InventoryRejectsTrailingBytesAndExtendedReplies() throws {
        XCTAssertNoThrow(try PM5TypeVTag(reply: typeVReply(Data([0, 0]) + uid)))
        XCTAssertThrowsError(try PM5TypeVTag(reply: typeVReply(Data([0, 0]) + uid + Data([1]))))
        XCTAssertThrowsError(try PM5TypeVTag(reply: typeVReply(Data([8, 0]) + uid)))
        XCTAssertThrowsError(try PM5TypeV.validatedRF(typeVReply(Data([1, 0x0F]))))
    }

    func testISO15693CommandsUseAddressAndLongWaitWithoutOption() throws {
        let read = try PM5TypeV.readBlock(255, uidLSB: uid)
        XCTAssertEqual(read[0], 0x31)
        XCTAssertEqual(Data(read[3..<14]), Data([0x22, 0x20]) + uid + Data([255]))
        let write = try PM5TypeV.writeBlock(4, uidLSB: uid, contents: Data([1, 2, 3, 4]))
        XCTAssertEqual(write[0], 0x71)
        XCTAssertEqual(write[3], 0x22)
        XCTAssertThrowsError(try PM5TypeV.packet(Data([0x26])))
    }

    func testISO15693TexasInstrumentsWriteRequestsEOFResponse() throws {
        // Pinned cmdhf15.c:3125 forces OPTION for E007 manufacturer UIDs.
        let tiUID = Data([1, 2, 3, 4, 5, 6, 0x07, 0xE0])
        let packet = try PM5TypeV.writeBlock(1, uidLSB: tiUID, contents: Data([1, 2, 3, 4]))
        XCTAssertEqual(packet[0], 0x71)
        XCTAssertEqual(packet[3], 0x62)
    }

    func testType2CapabilityContainerChecksVersionAccessAndCapacity() throws {
        XCTAssertEqual(try PM5Type2Memory(first16: firstPages()).pages, 40)
        XCTAssertEqual(try PM5Type2Memory(first16: firstPages(size: 0x6D)).userBytes, 872)
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(version: 0x20)))
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(access: 0x10)))
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(size: 0)))
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(size: 0xFF)))
        let wrapped = Data([0xFF]) + firstPages()
        XCTAssertEqual(try PM5Type2Memory(first16: wrapped.dropFirst()).pages, 40)
    }

    func testType2WriteGuardHonorsStaticLocksAndReadOnlyCC() throws {
        let writable = try PM5Type2Memory(first16: firstPages())
        XCTAssertNoThrow(try writable.validateUserWrite(page: 4))
        XCTAssertNoThrow(try writable.validateUserWrite(page: 15))
        for page in [-1, 0, 3, 16, 39, 224] {
            XCTAssertThrowsError(try writable.validateUserWrite(page: page))
        }
        for page in 4...15 {
            let locked = try PM5Type2Memory(first16: firstPages(locks: UInt16(1) << page))
            XCTAssertThrowsError(try locked.validateUserWrite(page: page))
            let other = page == 4 ? 5 : 4
            XCTAssertNoThrow(try locked.validateUserWrite(page: other))
        }
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(access: 0x0F)).validateUserWrite(page: 4))
        XCTAssertThrowsError(try PM5Type2Memory(first16: firstPages(size: 1)).validateUserWrite(page: 6))
        XCTAssertThrowsError(try writable.validateWrite(page: 16, model: nil, lockAndConfig: nil))
    }

    func testRawTypeAResponseRequiresExactLengthAndRawSelection() throws {
        let frame = Data([1, 0, 0, 0, 0x0A])
        XCTAssertTrue(try PM5TypeAResponse(reply: reply(PM5TypeA.reader, frame)).type2WriteAccepted())
        XCTAssertThrowsError(try PM5TypeAResponse(reply: reply(PM5TypeA.reader, frame + Data([0]))))
        XCTAssertThrowsError(try PM5TypeAResponse(reply: reply(PM5TypeA.reader, Data([1, 0, 1, 0, 0x0A]))).type2WriteAccepted())
    }

    func testType2EmulatorImageUsesPhysicalPagesAndChunkOffsets() throws {
        func capture(_ pages: Int, _ capacity: UInt8) -> Data {
            var dump = Data(count: 4 * pages)
            dump.replaceSubrange(12..<19, with: [0xE1, 0x10, capacity, 0, 3, 0, 0xFE])
            return dump
        }
        let small = try PM5EmulatorImage.type2(dump: capture(40, 0x12))
        XCTAssertEqual(small.bytes.count, 56 + 45 * 4)
        XCTAssertEqual(small.bytes[11], 44)
        XCTAssertEqual(small.bytes[6], 0x0F)
        XCTAssertEqual(small.tagType, 7)
        XCTAssertTrue(small.bytes[56..<65].contains { $0 != 0 })
        XCTAssertEqual(small.bytes[56 + 16 + 2], 0xFE)
        for pages in [128, 130] {
            let image = try PM5EmulatorImage.type2(dump: capture(pages, 0x3E))
            XCTAssertEqual(image.bytes.count, 56 + 135 * 4)
            XCTAssertEqual(image.bytes[11], 134)
            XCTAssertEqual(image.bytes[56 + 130 * 4 + 7], 0xFF)
            let sets = PM5EmulatorImage.memsetPayloads(for: image)
            XCTAssertEqual(sets.map { Array($0.prefix(5)) }, [[0, 0, 128, 4, 1], [128, 0, 21, 4, 0]])
            XCTAssertTrue(Data(sets.flatMap { $0.dropFirst(5) }) == image.bytes)
            XCTAssertEqual(PM5EmulatorImage.memgetPayload(block: 128, count: 21), Data([128, 0, 21, 4]))
        }
        let large = try PM5EmulatorImage.type2(dump: capture(222, 0x6D))
        XCTAssertEqual(large.bytes[11], 230)
        // The firmware reports a default NTAG215 version for a zero-version header.
        XCTAssertThrowsError(try PM5EmulatorImage.type2(dump: capture(16, 6)))
        XCTAssertThrowsError(try PM5EmulatorImage.type2(dump: capture(48, 0x16)))
        XCTAssertThrowsError(try PM5EmulatorImage.type2(dump: capture(129, 0x3E)))
        XCTAssertThrowsError(try PM5EmulatorImage.type2(dump: capture(135, 0x3E)))
        XCTAssertThrowsError(try PM5EmulatorImage.type2(dump: Data(count: 10)))
        let start = try PM5Emulation.hf14aFromEmulatorMemory(tagType: 7)
        XCTAssertEqual(start, Data([7]) + Data(count: 68))
        XCTAssertThrowsError(try PM5Emulation.hf14aFromEmulatorMemory(tagType: 1))
    }

    func testSimulatorUIDFlagsAndAllReservedFields() throws {
        for (length, flag): (Int, UInt16) in [(4, 0x10), (7, 0x20), (10, 0x30)] {
            let id = Data((1...length).map(UInt8.init))
            let payload = try PM5Emulation.hf14a(tagType: 2, uid: id, stopAfterReads: 5)
            XCTAssertEqual(payload.count, 69)
            XCTAssertEqual(PM5Wire.word16(payload, at: 1), flag)
            XCTAssertEqual(Data(payload[3..<3+length]), id)
            XCTAssertTrue(payload[3+length..<13].allSatisfy { $0 == 0 })
            XCTAssertEqual(payload[13], 5)
            XCTAssertTrue(payload[14...].allSatisfy { $0 == 0 })
        }
    }

    func testTracePreservesParityAndIgnoresPaddingWithoutInventingRecords() throws {
        var data = Data(PM5Wire.le32(100) + PM5Wire.le16(10) + PM5Wire.le16(0x8009))
        data.append(Data(repeating: 0xAA, count: 9))
        data.append(contentsOf: [0x12, 0x80])
        data.append(Data(repeating: 0, count: 16))
        let records = try PM5Trace.decode(data)
        XCTAssertEqual(records.count, 1)
        XCTAssertEqual(records[0].parity, Data([0x12, 0x80]))
        XCTAssertTrue(records[0].fromTag)
        XCTAssertEqual(try PM5Trace.decode((Data([0xFF]) + data).dropFirst()), records)
        XCTAssertEqual(try PM5Trace.decode(Data(repeating: 0, count: 16)), [])
        XCTAssertThrowsError(try PM5Trace.decode(Data(PM5Wire.le32(1) + [0, 0, 0, 0])))
    }

    func testTraceSupportsFirmwareSizedFramesAndLargeBuffers() throws {
        let length = 3000
        var data = Data(PM5Wire.le32(100) + PM5Wire.le16(10) + PM5Wire.le16(UInt16(length)))
        data.append(Data(repeating: 0xAA, count: length))
        data.append(Data(repeating: 0, count: (length + 7) / 8))
        XCTAssertEqual(try PM5Trace.decode(data).first?.frame.count, length)
        XCTAssertNoThrow(try PM5ChunkBuffer(byteCount: 131072))
        XCTAssertThrowsError(try PM5ChunkBuffer(byteCount: PM5Trace.maximumCaptureBytes + 1))
    }

    func testOverlappingChunkDoesNotPartiallyMutateBuffer() throws {
        var buffer = try PM5ChunkBuffer(byteCount: 4)
        try buffer.ingest(reply(PM5Command.downloadedBigBuf, Data(PM5Wire.le32(2) + [3, 4])))
        XCTAssertThrowsError(try buffer.ingest(reply(PM5Command.downloadedBigBuf, Data(PM5Wire.le32(0) + [1, 2, 3]))))
        XCTAssertEqual(buffer.bytesReceived, 2)
        XCTAssertEqual(buffer.data, Data([0, 0, 3, 4]))
        try buffer.ingest(reply(PM5Command.downloadedBigBuf, Data(PM5Wire.le32(0) + [1, 2])))
        XCTAssertEqual(try buffer.completed(), Data([1, 2, 3, 4]))
    }
}
