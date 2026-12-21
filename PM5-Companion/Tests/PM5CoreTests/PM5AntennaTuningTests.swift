import Foundation
import XCTest
@testable import PM5Wire

final class PM5AntennaTuningTests: XCTestCase {
    func testSweepUsesDivisorOrderAndOnlyMeasuredPoints() throws {
        var bytes = sweepPayload
        bytes[28 + 18] = 255 // Never measured; must not appear on the graph.
        bytes[28 + 19] = 3
        bytes[28 + 95] = 41
        bytes[28 + 255] = 1
        let sweep = try PM5AntennaSweep(reply: reply(0x0400, bytes))
        XCTAssertEqual(sweep.lf134Millivolts, 34_000)
        XCTAssertEqual(sweep.lf125Millivolts, 20_000)
        XCTAssertEqual(sweep.configuredMillivolts, 30_000)
        XCTAssertEqual(sweep.hfMillivolts, 9_000)
        XCTAssertEqual(sweep.configuredDivisor, 89)
        XCTAssertEqual(sweep.peak?.divisor, 95)
        XCTAssertEqual(sweep.peak?.frequencyKHz, 125)
        XCTAssertEqual(sweep.peak?.millivolts, 21_250)
        XCTAssertEqual(sweep.samples.count, 237)
        XCTAssertEqual(sweep.samples.first?.divisor, 255)
        XCTAssertEqual(sweep.samples.first?.frequencyKHz, 46.875)
        XCTAssertEqual(sweep.samples[160].millivolts, 20_992)
        XCTAssertEqual(sweep.samples.last?.frequencyKHz, 600)
        XCTAssertEqual(sweep.samples.last?.millivolts, 1536)
    }

    func testSweepRejectsMalformedFramesAndHandlesMissingPeak() throws {
        XCTAssertThrowsError(try PM5AntennaSweep(reply: reply(0x0401, sweepPayload)))
        XCTAssertThrowsError(try PM5AntennaSweep(reply: reply(0x0400, sweepPayload, status: -5)))
        XCTAssertThrowsError(try PM5AntennaSweep(reply: reply(0x0400, Data(sweepPayload.dropLast()))))
        XCTAssertThrowsError(try PM5AntennaSweep(reply: reply(0x0400, sweepPayload + Data([0]))))
        var bytes = sweepPayload
        bytes[20] = 18
        XCTAssertThrowsError(try PM5AntennaSweep(reply: reply(0x0400, bytes)))
        bytes.replaceSubrange(16..<24, with: Data(repeating: 0, count: 8))
        XCTAssertNil(try PM5AntennaSweep(reply: reply(0x0400, bytes)).peak)
    }

    func testLiveCommandsHaveExactlyOneHFByteOrTwoLFBytes() throws {
        XCTAssertEqual(PM5AntennaTuning.Mode.hf.command, 0x0401)
        XCTAssertEqual(PM5AntennaTuning.Mode.lf125.command, 0x0402)
        XCTAssertEqual(PM5AntennaTuning.Mode.hf.payload(for: .start), Data([1]))
        XCTAssertEqual(PM5AntennaTuning.Mode.lf125.payload(for: .sample), Data([2, 95]))
        XCTAssertEqual(PM5AntennaTuning.Mode.lf134.payload(for: .off), Data([3, 88]))
        XCTAssertEqual(try PM5AntennaTuning.Mode.hf.millivolts(reply(0x0401, Data([0x40, 0x9C, 0, 0]))), 40_000)
        XCTAssertThrowsError(try PM5AntennaTuning.Mode.hf.millivolts(reply(0x0401, Data([1, 2, 3]))))
        XCTAssertThrowsError(try PM5AntennaTuning.Mode.hf.millivolts(reply(0x0402, Data([1, 2, 3, 4]))))
        XCTAssertThrowsError(try PM5AntennaTuning.Mode.hf.millivolts(reply(0x0401, Data([1, 2, 3, 4]), status: -5)))
        XCTAssertThrowsError(try PM5AntennaTuning.Mode.hf.checkAcknowledgement(reply(0x0401, Data([0, 0, 0, 0]))))
    }

    func testRGBReleaseRequiresAnAllZeroTripletAndAnEmptyAck() throws {
        let release = PM5AntennaRGB.release
        XCTAssertEqual(release.payload, Data([0, 0, 0]))
        XCTAssertEqual(PM5AntennaRGB(red: 255, green: 13, blue: 80).payload, Data([255, 13, 80]))
        try PM5AntennaRGB.checkAcknowledgement(reply(0x0178, Data()))
        XCTAssertThrowsError(try PM5AntennaRGB.checkAcknowledgement(reply(0x0178, Data([0]))))
        XCTAssertThrowsError(try PM5AntennaRGB.checkAcknowledgement(reply(0x0178, Data(), status: -5)))
    }

    func testTuningRequiresReviewedFirmwareAndUsesActualLFBit() throws {
        var bytes = Data([13, 0, 0, 0, 0, 0x04, 0x32, 0x06, 0, 0x80, 0, 0, 0x10, 0xe0, 0x0f, 0, 0x20, 0])
        let withLF = try PM5Capabilities(reply: reply(0x0112, bytes))
        XCTAssertTrue(withLF.supports(0x0400))
        XCTAssertTrue(withLF.supports(0x0402))
        bytes[9] = 0
        let noLF = try PM5Capabilities(reply: reply(0x0112, bytes))
        XCTAssertFalse(noLF.supports(0x0400))
        XCTAssertFalse(noLF.supports(0x0402))
        XCTAssertTrue(noLF.supports(0x0401))
        XCTAssertTrue(noLF.supports(0x0178))
        bytes[12] = 0
        let notPM5 = try PM5Capabilities(reply: reply(0x0112, bytes))
        XCTAssertFalse(notPM5.supports(0x0401))
        XCTAssertFalse(notPM5.supports(0x0178))
        XCTAssertTrue(PM5Capabilities.reportsAntennaTuningOS("OS.... Iceman/master/gc1dc5df9e-suspect"))
        XCTAssertFalse(PM5Capabilities.reportsAntennaTuningOS("OS.... Iceman/master/g85287c5ae-suspect"))
        XCTAssertFalse(PM5Capabilities.reportsAntennaTuningOS("OS.... Iceman/master/gc1dc5df9e-dirty"))
    }

    private var sweepPayload: Data {
        Data([0xD0, 0x84, 0, 0, 0x20, 0x4E, 0, 0, 0x30, 0x75, 0, 0, 0x28, 0x23, 0, 0,
              0x02, 0x53, 0, 0, 95, 0, 0, 0, 89, 0, 0, 0]) + Data(repeating: 0, count: 256)
    }

    private func reply(_ command: UInt16, _ bytes: Data, status: Int8 = 0) -> PM5Reply {
        PM5Reply(command: command, status: status, reason: 0, payload: bytes)
    }
}
