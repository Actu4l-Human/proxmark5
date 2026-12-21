import XCTest
@testable import PM5Wire

final class PM5FlashWireTests: XCTestCase {
    func testOSRangeFrameAndCRC() {
        let start = PM5Flash.frame(PM5Flash.Command.startFlash, 0x08004000, 0x08100000, 0)
        XCTAssertEqual(start.count, 544)
        XCTAssertEqual(Array(start.prefix(24)), [5, 0, 0, 0, 0, 0, 0, 0,
                                                 0, 0x40, 0, 8, 0, 0, 0, 0,
                                                 0, 0, 0x10, 8, 0, 0, 0, 0])
        XCTAssertTrue(start.dropFirst(24).allSatisfy { $0 == 0 })
        XCTAssertEqual(PM5Flash.crc32(Data("123456789".utf8)), 0x340BC6D9)
    }

    private let header = Data([0x50, 0x4D, 0x33, 0x62, 24, 0, 0, 0, 0xFF, 0])
    private let args = Data([0, 0x40, 0, 8, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x80])
    private let ack = PM5FlashReply(command: 0xFF, arg0: 0x08004000, arg1: 1, arg2: 1 << 63)

    func testFragmentedAndCoalescedMIXAfterNG() {
        let packet = header + args + Data([0x62, 0x33])
        let debug = Data([0x50, 0x4D, 0x33, 0x62, 1, 0x80, 0, 0, 0, 1, 42, 0x62, 0x33])
        var decoder = PM5FlashDecoder()
        XCTAssertEqual(decoder.append(packet), [ack])
        XCTAssertEqual(decoder.append(debug + packet + packet), [ack, ack])
        XCTAssertEqual((debug + packet).flatMap { decoder.append(Data([$0])) }, [ack])
        let crc = PM5Wire.crcA(header + args)
        XCTAssertEqual(decoder.append(header + args + Data([UInt8(crc >> 8), UInt8(truncatingIfNeeded: crc)])), [ack])
        XCTAssertTrue(decoder.append(header + args + Data([0, 0])).isEmpty)
        decoder.reset()
        XCTAssertEqual(decoder.append(packet), [ack])
    }

    func testOldDeviceInfo() {
        var bytes = Data(repeating: 0, count: 544)
        bytes[8] = 0x0B
        var decoder = PM5FlashDecoder()
        XCTAssertTrue(decoder.append(bytes.prefix(543)).isEmpty)
        XCTAssertEqual(decoder.append(bytes.suffix(1)), [PM5FlashReply(command: 0, arg0: 11, arg1: 0, arg2: 0)])
    }
}
