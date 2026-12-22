import Foundation
import PM5Wire
import XCTest
@testable import PM5DesktopCore

@MainActor
final class PM5USBToolsTests: XCTestCase {
    private func connected(_ fixture: SimulatedPM5? = nil) async -> (PM5USBSession, SimulatedPM5) {
        let device = fixture ?? SimulatedPM5()
        let session = PM5USBSession(backupFolder: FileManager.default.temporaryDirectory)
        await session.connect(over: device)
        XCTAssertEqual(session.state, .connected, session.problem ?? "")
        return (session, device)
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                XCTFail("The PM5 operation didn’t reach the expected state.")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func finish(_ session: PM5USBSession, _ device: SimulatedPM5) async throws {
        try await waitUntil { session.operation == nil }
        XCTAssertFalse(device.fieldIsOn)
    }

    func testSweepReports125KHzPeakAndLeavesFieldOff() async throws {
        let (session, device) = await connected()
        session.measureAntennaSweep()
        try await finish(session, device)
        XCTAssertNil(session.problem)
        let sweep = try XCTUnwrap(session.antennaSweep)
        XCTAssertEqual(sweep.peak?.frequencyKHz, 125)
        XCTAssertEqual(sweep.lf125Millivolts, 23_400)
        XCTAssertEqual(sweep.hfMillivolts, 12_750)
    }

    func testLiveTuningStopsOnRequestAndOnButtonWithoutMistakingTheTrailingSampleForOff() async throws {
        let (session, device) = await connected()
        for (mode, millivolts) in [(PM5AntennaTuning.Mode.lf125, 23_400), (.hf, 12_750)] {
            session.startLiveTuning(mode)
            try await waitUntil { session.liveAntennaReading?.mode == mode }
            XCTAssertEqual(session.liveAntennaReading?.millivolts, UInt32(millivolts))
            if mode == .lf125 { session.stop() } else { device.pressButton() }
            try await finish(session, device)
            XCTAssertNil(session.problem)
            XCTAssertEqual(session.state, .connected)
        }
    }

    func testStoppedCaptureDownloadsOriginalBytesAndDecodesReaderAndTagFrames() async throws {
        let (session, device) = await connected()
        for stop in [{ session.stop() }, { device.pressButton() }] {
            session.captureTraffic()
            try await waitUntil { device.recordingTraffic }
            stop()
            try await finish(session, device)
            XCTAssertNil(session.problem)
            let capture = try XCTUnwrap(session.trafficCapture)
            XCTAssertEqual(capture.bytes, Data([1, 0, 0, 0, 8, 0, 1, 0, 0x26, 0,
                                               0x6D, 0, 0, 0, 16, 0, 2, 0x80, 0x44, 0, 0]))
            XCTAssertEqual(capture.trace.records.map(\.fromTag), [false, true])
            XCTAssertEqual(capture.trace.analysis.first?.annotation, "REQA candidate")
            let report = capture.textReport()
            XCTAssertTrue(report.contains("Reader → Tag\t26\tREQA candidate"))
            XCTAssertTrue(report.contains("Tag → Reader\t4400\tTag frame (unclassified)"))
        }
    }

    func testTruncatedDownloadDoesNotPublishPartialTraffic() async throws {
        let (session, device) = await connected()
        device.truncatesTraceDownload = true
        session.captureTraffic()
        try await waitUntil { device.recordingTraffic }
        session.stop()
        try await finish(session, device)
        XCTAssertNil(session.trafficCapture)
        XCTAssertTrue(session.problem?.contains("missing bytes") == true, session.problem ?? "")
        XCTAssertEqual(session.state, .connected)
    }

    func testVerifiedEmulationOfLastReadTagStartsSeparatelyAndStopsOnButton() async throws {
        let (session, device) = await connected()
        session.findTag()
        try await finish(session, device)
        session.readMemory()
        try await finish(session, device)
        let memory = try XCTUnwrap(session.capture)
        session.loadEmulatorImage(memory)
        try await finish(session, device)
        XCTAssertEqual(session.loadedEmulatorImage, memory.name)
        XCTAssertFalse(device.emulating)
        XCTAssertEqual(device.emulatorMemory[72..<(56 + memory.bytes.count)], memory.bytes.dropFirst(16))
        XCTAssertNotEqual(device.emulatorMemory[56..<65], memory.bytes.prefix(9))
        XCTAssertTrue(device.emulatorMemory[12..<44].allSatisfy { $0 == 0 })
        XCTAssertEqual(device.emulatorMemory[56 + 131 * 4 + 3], 0xFF)
        XCTAssertTrue(device.emulatorMemory[(56 + 133 * 4)..<(56 + 135 * 4)].allSatisfy { $0 == 0 })
        session.startLoadedEmulation()
        try await waitUntil { device.emulating }
        device.pressButton()
        try await finish(session, device)
        XCTAssertFalse(device.emulating)
        XCTAssertNil(session.problem)
        XCTAssertNil(session.loadedEmulatorImage, "A reader may have changed the image during emulation")
        let starts = device.commands.filter { $0 == PM5Command.hf14aSimulate }.count
        session.startLoadedEmulation()
        try await finish(session, device)
        XCTAssertEqual(device.commands.filter { $0 == PM5Command.hf14aSimulate }.count, starts)
    }

    func testEmulatorReadbackMismatchNeverStartsAndCanBeRetried() async throws {
        let (session, device) = await connected()
        let image = try PM5EmulatorImage.type2(dump: device.ntag.prefix(512))
        device.corruptsEmulatorReadback = true
        session.emulate(image, named: "Test image")
        try await finish(session, device)
        XCTAssertTrue(session.problem?.contains("verification mismatch") == true)
        XCTAssertFalse(device.commands.contains(PM5Command.hf14aSimulate))
        XCTAssertNil(session.loadedEmulatorImage)

        device.corruptsEmulatorReadback = false
        session.emulate(image, named: "Test image")
        try await waitUntil { device.emulating }
        session.stop()
        try await finish(session, device)
        XCTAssertFalse(device.emulating)
        XCTAssertNil(session.problem)
    }

    func testEachToolRecoversAfterUnplug() async throws {
        for tool in ["tuning", "traffic", "emulation"] {
            let (session, device) = await connected()
            switch tool {
            case "tuning": session.startLiveTuning(.hf)
            case "traffic": session.captureTraffic()
            default:
                let image = try PM5EmulatorImage.type2(dump: device.ntag.prefix(512))
                session.emulate(image, named: "Test image")
            }
            try await waitUntil { device.fieldIsOn || device.recordingTraffic || device.emulating }
            device.unplug()
            try await finish(session, device)
            XCTAssertEqual(session.state, .disconnected, tool)
            XCTAssertNotNil(session.problem, tool)
            XCTAssertNil(session.trafficCapture, tool)
            XCTAssertNil(session.loadedEmulatorImage, tool)
            await session.connect(over: SimulatedPM5())
            XCTAssertEqual(session.state, .connected, tool)
        }
    }

    func testUnplugDuringDownloadDoesNotPublishAndAReplacementCanCapture() async throws {
        let (session, device) = await connected()
        device.unplugsDuringTraceDownload = true
        session.captureTraffic()
        try await waitUntil { device.recordingTraffic }
        session.stop()
        try await finish(session, device)
        XCTAssertEqual(session.state, .disconnected)
        XCTAssertNil(session.trafficCapture)

        let replacement = SimulatedPM5()
        await session.connect(over: replacement)
        session.captureTraffic()
        try await waitUntil { replacement.recordingTraffic }
        replacement.pressButton()
        try await finish(session, replacement)
        XCTAssertEqual(session.trafficCapture?.trace.records.count, 2)
    }

    func testStopBeforeTheStartFrameDoesNotStartEmulation() async throws {
        let (session, device) = await connected()
        let image = try PM5EmulatorImage.type2(dump: device.ntag.prefix(512))
        session.emulate(image, named: "Test image")
        session.stop()
        try await finish(session, device)
        XCTAssertNil(session.problem)
        XCTAssertNil(session.loadedEmulatorImage)
        XCTAssertFalse(device.commands.contains(PM5EmulatorImage.memset))
        XCTAssertFalse(device.commands.contains(PM5Command.hf14aSimulate))
    }

    func testFailedSniffTurnsFieldOffAndCanRestart() async throws {
        let (session, device) = await connected()
        device.sniffCompletionStatus = 0xFF
        session.captureTraffic()
        try await waitUntil { device.recordingTraffic }
        device.pressButton()
        try await finish(session, device)
        XCTAssertTrue(session.problem?.contains("Capture traffic") == true)
        XCTAssertFalse(device.commands.contains(PM5Command.downloadBigBuf))
        XCTAssertEqual(session.state, .connected)

        device.sniffCompletionStatus = 0
        session.captureTraffic()
        try await waitUntil { device.recordingTraffic }
        session.stop()
        try await finish(session, device)
        XCTAssertEqual(session.trafficCapture?.trace.records.count, 2)
    }

    func testCaptureDoesNotDownloadWithoutItsCompletionReply() async throws {
        let (session, device) = await connected()
        device.omitsSniffCompletion = true
        session.captureTraffic()
        try await waitUntil { device.recordingTraffic }
        session.stop()
        try await finish(session, device)
        XCTAssertEqual(session.state, .connected)
        XCTAssertTrue(session.problem?.contains("didn’t confirm") == true)
        XCTAssertFalse(device.commands.contains(PM5Command.downloadBigBuf))
        XCTAssertNil(session.trafficCapture)
    }

    func testUnsupportedFirmwareNeverStartsTools() async throws {
        let device = SimulatedPM5(osRevision: "85287c5ae", hasTypeA: false)
        let (session, _) = await connected(device)
        let image = try PM5EmulatorImage.type2(dump: device.ntag.prefix(512))
        for start in [{ session.measureAntennaSweep() }, { session.startLiveTuning(.hf) },
                      { session.captureTraffic() }, { session.emulate(image, named: "Test image") }] {
            start()
            try await finish(session, device)
            XCTAssertNotNil(session.problem)
        }
        XCTAssertTrue(Set(device.commands).isDisjoint(with: [PM5AntennaSweep.command, PM5AntennaTuning.Mode.hfCommand,
                                                            PM5Command.hf14aSniff, PM5EmulatorImage.memset]))
        XCTAssertEqual(session.state, .connected)
    }
}

