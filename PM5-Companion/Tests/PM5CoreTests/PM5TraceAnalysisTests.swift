import Foundation
import XCTest
@testable import PM5Wire

final class PM5TraceAnalysisTests: XCTestCase {
    private func frame(_ data: Data, id: Int = 0, stamp: UInt32 = 0,
                       duration: UInt16 = 10, tag: Bool = false, parity: Data = Data()) -> PM5TraceRecord {
        PM5TraceRecord(id: id, timestamp: stamp, duration: duration, fromTag: tag, frame: data, parity: parity)
    }

    private func crc(_ bytes: [UInt8]) -> Data {
        Data(bytes + PM5Wire.le16(PM5Wire.crcA(bytes)))
    }

    func testRequiresObservedActivationBeforeCheckingPlaintextCRC() {
        let records = [frame(crc([0x30, 4])), frame(Data([0x26]), id: 1),
                       frame(Data([0x44, 0x00]), id: 2, tag: true),
                       frame(Data([0x93, 0x20]), id: 3),
                       frame(crc([0x93, 0x70, 1, 2, 3, 4, 4]), id: 4),
                       frame(crc([0x30, 4]), id: 5)]
        let result = PM5TraceAnalysis.hf14a(records)
        XCTAssertEqual(result[0].annotation, "Reader frame (unclassified)")
        XCTAssertEqual(result[0].crcA, .notChecked)
        XCTAssertEqual(result[1].annotation, "REQA candidate")
        XCTAssertEqual(result[1].crcA, .notChecked)
        XCTAssertEqual(result[2].annotation, "Tag frame (unclassified)")
        XCTAssertEqual(result[2].crcA, .notChecked)
        XCTAssertEqual(result[3].annotation, "Anticollision CL1")
        XCTAssertEqual(result[3].crcA, .notChecked)
        XCTAssertEqual(result[4].annotation, "SELECT CL1")
        XCTAssertEqual(result[4].crcA, .valid)
        XCTAssertEqual(result[5].annotation, "READ block/page 4")
        XCTAssertEqual(result[5].crcA, .valid)
    }

    func testAuthenticationHidesSubsequentCiphertextEvenIfItLooksLikeACommand() {
        let result = PM5TraceAnalysis.hf14a([
            frame(Data([0x52])), frame(crc([0x60, 4])),
            frame(crc([0x30, 4])), frame(Data([0x52])), frame(crc([0x30, 4]))
        ])
        XCTAssertEqual(result[1].annotation, "Authenticate key A")
        XCTAssertEqual(result[1].crcA, .valid)
        XCTAssertEqual(result[2].annotation, "Reader frame (unclassified)")
        XCTAssertEqual(result[2].crcA, .notChecked)
        XCTAssertEqual(result[4].crcA, .valid)
    }

    func testBadCRCAndUnknownReaderFramesInvalidatePlaintextContext() {
        var broken = crc([0x30, 4])
        broken[3] ^= 1
        let result = PM5TraceAnalysis.hf14a([
            frame(Data([0x26])), frame(broken), frame(crc([0x30, 4])),
            frame(Data([0x52])), frame(Data([0x7F, 0x01])), frame(crc([0x30, 4]))
        ])
        XCTAssertEqual(result[1].crcA, .invalid)
        XCTAssertEqual(result[2].crcA, .notChecked)
        XCTAssertEqual(result[4].annotation, "Reader frame (unclassified)")
        XCTAssertEqual(result[5].crcA, .notChecked)
    }

    func testKnownLengthsDistinguishGetVersionWriteAndFastRead() {
        let result = PM5TraceAnalysis.hf14a([
            frame(Data([0x52])), frame(crc([0x60])), frame(crc([0x3A, 4, 8])),
            frame(crc([0xA2, 4, 1, 2, 3, 4])), frame(crc([0x50, 0])), frame(crc([0x30, 4]))
        ])
        XCTAssertEqual(result[1].annotation, "GET_VERSION")
        XCTAssertEqual(result[2].annotation, "FAST_READ pages 4–8")
        XCTAssertEqual(result[3].annotation, "WRITE page 4")
        XCTAssertEqual(result[4].annotation, "HALT")
        XCTAssertTrue(result[1...4].allSatisfy { $0.crcA == .valid })
        XCTAssertEqual(result[5].crcA, .notChecked)
    }

    func testRATSAndPasswordAuthEndPlaintextClassification() {
        for command in [[UInt8(0xE0), 0x80], [0x1A, 0], [0x1B, 1, 2, 3, 4]] {
            let result = PM5TraceAnalysis.hf14a([frame(Data([0x26])), frame(crc(command)), frame(crc([0x30, 4]))])
            XCTAssertEqual(result[1].crcA, .valid)
            XCTAssertEqual(result[2].crcA, .notChecked)
        }
    }

    func testWrapSafeTimingAndDiscontinuity() throws {
        let result = PM5TraceAnalysis.hf14a([
            frame(Data([0x26]), stamp: UInt32.max - 99, duration: 100),
            frame(Data([0x52]), stamp: 20),
            frame(Data([0x26]), stamp: 10)
        ])
        XCTAssertNil(result[0].startDeltaMicroseconds)
        XCTAssertEqual(try XCTUnwrap(result[1].startDeltaMicroseconds), 120 / 13.56, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(result[1].gapMicroseconds), 20 / 13.56, accuracy: 0.000001)
        XCTAssertNil(result[2].startDeltaMicroseconds)
        XCTAssertNil(result[2].gapMicroseconds)
        XCTAssertEqual(result[0].durationMicroseconds, 100 / 13.56, accuracy: 0.000001)
    }

    func testOverlapAndSaturatedDurationsDoNotInventAnExactGap() {
        let overlap = PM5TraceAnalysis.hf14a([
            frame(Data([0x26]), stamp: 100, duration: 20), frame(Data([0x52]), stamp: 110)
        ])
        XCTAssertNotNil(overlap[1].startDeltaMicroseconds)
        XCTAssertNil(overlap[1].gapMicroseconds)
        let saturated = PM5TraceAnalysis.hf14a([
            frame(Data([0x26]), duration: .max), frame(Data([0x52]), stamp: 70000)
        ])
        XCTAssertTrue(saturated[0].durationIsSaturated)
        XCTAssertNil(saturated[1].gapMicroseconds)
    }

    func testRetainsOriginalRecordsAndParityWithoutDeclaringParityCorrect() {
        let record = frame(Data([0x26]), id: 42, parity: Data([0x81, 0x00]))
        let before = record
        let result = PM5TraceAnalysis.hf14a([record])
        XCTAssertEqual(record, before)
        XCTAssertEqual(result[0].id, 42)
        XCTAssertEqual(result[0].parityHex, "8100")
        XCTAssertEqual(result[0].crcA, .notChecked)
        XCTAssertEqual(PM5TraceAnalysis.microseconds(carrierTicks: 1356), 100, accuracy: 0.000001)
    }

    func testTwoSecondJumpEndsPlaintextClassification() throws {
        let read = frame(crc([0x30, 0x04, 0xAA, 0xBB]), stamp: 27_120_000) // exactly 2 s of carrier
        let result = PM5TraceAnalysis.hf14a([
            frame(Data([0x26]), stamp: 0, duration: 10),
            read
        ])
        XCTAssertEqual(result[0].annotation, "REQA candidate")
        XCTAssertEqual(result[1].annotation, "Reader frame (unclassified)",
                       "A >1 s gap is a discontinuity: classification must stop")
        XCTAssertNil(result[1].gapMicroseconds)
    }
}
