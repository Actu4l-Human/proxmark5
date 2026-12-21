import Foundation
import XCTest
@testable import PM5Wire

final class PM5PowerSettingsTests: XCTestCase {
    func testPowerRequestsUseFirmwareOpcodesAndPayloads() {
        XCTAssertEqual(PM5PowerSave.command, 0x0180)
        XCTAssertEqual(PM5PowerSave.get(), Data())
        XCTAssertEqual(PM5PowerSave.set(false), Data([0]))
        XCTAssertEqual(PM5PowerSave.set(true), Data([1]))

        XCTAssertEqual(PM5BWMPowerSave.command, 0x0181)
        XCTAssertEqual(PM5BWMPowerSave.get(), Data([0]))
        XCTAssertEqual(PM5BWMPowerSave.set(false), Data([1, 0]))
        XCTAssertEqual(PM5BWMPowerSave.set(true), Data([1, 1]))

        XCTAssertEqual(PM5BWMWiFiSleep.command, 0x0182)
        XCTAssertEqual(PM5BWMWiFiSleep.get(), Data([0]))
        XCTAssertEqual(PM5BWMWiFiSleep.set(.none), Data([1, 0]))
        XCTAssertEqual(PM5BWMWiFiSleep.set(.minimum), Data([1, 1]))
        XCTAssertEqual(PM5BWMWiFiSleep.set(.maximum), Data([1, 2]))

        XCTAssertEqual(PM5BWMCharge.command, 0x017A)
        XCTAssertEqual(PM5BWMCharge.set(false), Data([0]))
        XCTAssertEqual(PM5BWMCharge.set(true), Data([1]))
    }

    func testPowerSaveDecodesBothStates() throws {
        XCTAssertFalse(try PM5PowerSave.state(reply(0x0180, [0])))
        XCTAssertTrue(try PM5PowerSave.state(reply(0x0180, [1])))
        XCTAssertFalse(try PM5BWMPowerSave.state(reply(0x0181, [0])))
        XCTAssertTrue(try PM5BWMPowerSave.state(reply(0x0181, [1])))
    }

    func testPowerSaveRejectsWrongCommandsFailedStatusesAndInvalidLengths() {
        for (command, otherCommand, state) in [
            (UInt16(0x0180), UInt16(0x0181), PM5PowerSave.state),
            (UInt16(0x0181), UInt16(0x0180), PM5BWMPowerSave.state)
        ] {
            XCTAssertThrowsError(try state(reply(otherCommand, [1])))
            XCTAssertThrowsError(try state(reply(command, [1], status: -6)))
            XCTAssertThrowsError(try state(reply(command, [])))
            XCTAssertThrowsError(try state(reply(command, [1, 0])))
        }
    }

    func testWiFiSleepDecodesConfiguredModeAndWhetherWiFiIsOff() throws {
        XCTAssertEqual(PM5BWMWiFiSleep.Mode.allCases, [.none, .minimum, .maximum])

        let legacy = try PM5BWMWiFiSleep(reply: reply(0x0182, [2]))
        XCTAssertEqual(legacy.mode, .maximum)
        XCTAssertTrue(legacy.wifiOff)

        let off = try PM5BWMWiFiSleep(reply: reply(0x0182, [1, 0xFF]))
        XCTAssertEqual(off.mode, .minimum)
        XCTAssertTrue(off.wifiOff)

        let running = try PM5BWMWiFiSleep(reply: reply(0x0182, [0, 2]))
        XCTAssertEqual(running.mode, .none)
        XCTAssertFalse(running.wifiOff)
    }

    func testWiFiSleepRejectsWrongCommandFailedStatusInvalidLengthAndUnknownMode() {
        XCTAssertThrowsError(try PM5BWMWiFiSleep(reply: reply(0x0181, [1])))
        XCTAssertThrowsError(try PM5BWMWiFiSleep(reply: reply(0x0182, [1], status: -6)))
        XCTAssertThrowsError(try PM5BWMWiFiSleep(reply: reply(0x0182, [])))
        XCTAssertThrowsError(try PM5BWMWiFiSleep(reply: reply(0x0182, [1, 2, 0])))
        XCTAssertThrowsError(try PM5BWMWiFiSleep(reply: reply(0x0182, [3, 0xFF])))
    }

    func testChargingRequiresAnEmptySuccessfulAcknowledgementForThatCommand() throws {
        XCTAssertThrowsError(try PM5BWMCharge.check(reply(0x0180, [])))
        XCTAssertThrowsError(try PM5BWMCharge.check(reply(0x017A, [], status: -6)))
        XCTAssertThrowsError(try PM5BWMCharge.check(reply(0x017A, [0])))
        try PM5BWMCharge.check(reply(0x017A, []))
    }

    private func reply(_ command: UInt16, _ bytes: [UInt8], status: Int8 = 0) -> PM5Reply {
        PM5Reply(command: command, status: status, reason: 0, payload: Data(bytes))
    }
}
