import Foundation
import XCTest
@testable import PM5Wire

final class PM5BWMInfoTests: XCTestCase {
    func testDecodesPackedChipHeapAndForwardingCounters() throws {
        let info = try PM5BWMInfo(reply: reply(header()))
        XCTAssertEqual(info.summaryLines, [
            "Chip: ESP32-C2 v1.2, flash 4194304 bytes",
            "BWM power save: on",
            "Free heap: 4096 bytes",
            "Heap lowest: 3072 bytes, largest block: 2048 bytes",
            "Forwarding: 513 frames, 770 ACKs, 1027 errors",
            "Forwarding gate: 1284 timeouts, 1541 forgotten"
        ])
    }

    func testNoModuleReplyReportsOnlyPM5Counters() throws {
        var payload = header(flags: 0, heapCount: 0)
        payload[58] = 14
        payload += runtime()
        let info = try PM5BWMInfo(reply: reply(payload))
        XCTAssertEqual(info.summaryLines, [
            "BWM did not answer; PM5-side counters only",
            "Forwarding: 513 frames, 770 ACKs, 1027 errors",
            "Forwarding gate: 1284 timeouts, 1541 forgotten"
        ])
    }

    func testLegacyHeapCountDoesNotReportHistoryOrUnflaggedFields() throws {
        let info = try PM5BWMInfo(reply: reply(header(flags: 1, heapCount: 1)))
        XCTAssertEqual(info.summaryLines, [
            "Free heap: 4096 bytes",
            "Forwarding: 513 frames, 770 ACKs, 1027 errors",
            "Forwarding gate: 1284 timeouts, 1541 forgotten"
        ])
    }

    func testChipAndPowerSaveValidityFlagsAreIndependent() throws {
        let chipOnly = try PM5BWMInfo(reply: reply(header(flags: 3, heapCount: 0)))
        XCTAssertEqual(chipOnly.summaryLines.first, "Chip: ESP32-C2 v1.2, flash 4194304 bytes")
        XCTAssertFalse(chipOnly.summaryLines.contains { $0.hasPrefix("BWM power save:") })

        var powerOnly = header(flags: 5, heapCount: 0)
        powerOnly[13] = 0
        let info = try PM5BWMInfo(reply: reply(powerOnly))
        XCTAssertEqual(info.summaryLines.first, "BWM power save: off")
        XCTAssertFalse(info.summaryLines.contains { $0.hasPrefix("Chip:") || $0.contains("heap") })
    }

    func testRuntimeLengthIsClampedToReceivedBytes() throws {
        var payload = header()
        payload[58] = 0xFF
        payload[59] = 0xFF
        payload += runtime()
        let info = try PM5BWMInfo(reply: reply(payload))
        XCTAssertEqual(Array(info.summaryLines.suffix(2)), [
            "Uptime: 305419896 s, last reset: brownout",
            "UART RX errors: overflow 513, ring full 1027, CRC 1541, timeouts 2055"
        ])

        let truncated = try PM5BWMInfo(reply: reply(Data(payload.dropLast())))
        XCTAssertFalse(truncated.summaryLines.contains { $0.hasPrefix("Uptime:") || $0.hasPrefix("UART RX") })

        payload[58] = 13
        payload[59] = 0
        let declaredShort = try PM5BWMInfo(reply: reply(payload))
        XCTAssertFalse(declaredShort.summaryLines.contains { $0.hasPrefix("Uptime:") || $0.hasPrefix("UART RX") })
    }

    func testRuntimeResetReasonsIncludeUnknownFutureValues() throws {
        let reasons = ["unknown", "power-on", "external", "software", "panic", "int watchdog", "task watchdog",
                       "watchdog", "deep sleep", "brownout", "sdio", "usb", "jtag", "efuse", "power glitch",
                       "cpu lockup", "?"]
        var payload = header()
        payload[58] = 14
        payload += runtime()
        for (code, reason) in reasons.enumerated() {
            payload[64] = UInt8(code)
            let info = try PM5BWMInfo(reply: reply(payload))
            XCTAssertTrue(info.summaryLines.contains("Uptime: 305419896 s, last reset: \(reason)"), "reset code \(code)")
        }
    }

    func testRejectsWrongCommandErrorStatusAndTruncatedHeader() {
        let invalidReplies = [reply(header(), command: PM5Wire.Command.ping), reply(header(), status: -6),
                              reply(Data(header().dropLast()))]
        for invalid in invalidReplies {
            XCTAssertThrowsError(try PM5BWMInfo(reply: invalid)) { error in
                XCTAssertEqual(error as? PM5FeatureError,
                               .invalidResponse("BWM diagnostics are unavailable in this firmware."))
            }
        }
    }

    private func reply(_ payload: Data, command: UInt16 = 0x018D, status: Int8 = 0) -> PM5Reply {
        PM5Reply(command: command, status: status, reason: 0, payload: payload)
    }

    private func header(flags: UInt8 = 7, heapCount: UInt8 = 3) -> Data {
        Data([
            flags, 12, 0, 102, 0,                 // flags, chip model, package, revision
            0, 0, 0, 0, 0, 0, 0x40, 0,          // flash ID, 4 MiB flash size
            1, heapCount,                        // power save, populated heap words
            0, 0x10, 0, 0, 0, 0x0C, 0, 0, 0, 0x08, 0, 0, // free, lowest, largest block
            0, 0,                                // tracked client, tagged forwarding
            1, 2, 0, 0, 2, 3, 0, 0, 3, 4, 0, 0, // frames, ACKs, errors
            4, 5, 0, 0, 5, 6, 0, 0,             // timeouts, forgotten
            0, 0, 0, 0, 0, 0, 0, 0, 0,          // peak and in-flight counts
            0, 0                                 // runtime length
        ])
    }

    private func runtime() -> Data {
        Data([0x78, 0x56, 0x34, 0x12, 9, 1, 2, 3, 4, 5, 6, 7, 8, 0])
    }
}
