import Foundation
import XCTest
@testable import PM5Wire

/// Payloads follow bwm_autooff_status_t and bwm_ble_status_t at 85287c5ae.
final class PM5BWMSettingsTests: XCTestCase {
    private func autoOffReply(_ payload: Data, status: Int8 = 0) -> PM5Reply {
        PM5Reply(command: PM5BWMAutoOff.command, status: status, reason: 0, payload: payload)
    }

    func testAutoOffRequestsUseKeepSentinelsAndPackedSeconds() throws {
        XCTAssertEqual(PM5BWMAutoOff.get(), Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]))
        XCTAssertEqual(try PM5BWMAutoOff.set(enabled: true, idleSeconds: 300, unplugPowersOff: false),
                       Data([0x02, 1, 0x2C, 0x01, 0, 0, 0]))
        XCTAssertEqual(try PM5BWMAutoOff.set(enabled: false, idleSeconds: 0, unplugPowersOff: true),
                       Data([0x02, 0, 0, 0, 0, 0, 1]))
        XCTAssertNoThrow(try PM5BWMAutoOff.set(enabled: true, idleSeconds: PM5BWMAutoOff.maximumIdleSeconds,
                                               unplugPowersOff: true))
        XCTAssertThrowsError(try PM5BWMAutoOff.set(enabled: true, idleSeconds: PM5BWMAutoOff.maximumIdleSeconds + 1,
                                                   unplugPowersOff: true))
    }

    func testAutoOffReplyRequiresTheFifteenByteStatus() throws {
        let settings = try PM5BWMAutoOff(reply: autoOffReply(Data([1, 0x2C, 0x01, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 1, 1])))
        XCTAssertTrue(settings.enabled)
        XCTAssertEqual(settings.idleSeconds, 300)
        XCTAssertTrue(settings.persisted)
        XCTAssertTrue(settings.unplugPowersOff)
        let off = try PM5BWMAutoOff(reply: autoOffReply(Data(repeating: 0, count: 15)))
        XCTAssertFalse(off.enabled)
        XCTAssertFalse(off.persisted)
        XCTAssertThrowsError(try PM5BWMAutoOff(reply: autoOffReply(Data(repeating: 0, count: 1))))
        XCTAssertThrowsError(try PM5BWMAutoOff(reply: autoOffReply(Data(repeating: 0, count: 14))))
        XCTAssertThrowsError(try PM5BWMAutoOff(reply: autoOffReply(Data(repeating: 0, count: 15), status: 1)))
    }

    func testPairingAndPasskeyPayloads() throws {
        XCTAssertEqual(PM5BLESecurity.pairing(true), Data([0x02, 1]))
        XCTAssertEqual(PM5BLESecurity.pairing(false), Data([0x02, 0]))
        XCTAssertEqual(try PM5BLESecurity.passkey("482913"), Data([0x03, 0x34, 0x38, 0x32, 0x39, 0x31, 0x33]))
        for rejected in ["12345", "12a456", "123456"] {
            XCTAssertThrowsError(try PM5BLESecurity.passkey(rejected), rejected)
        }
    }

    func testFactoryPasskeyIsFlaggedFromReplyBytes() throws {
        var data = Data([1, 2, 1]) + Data("123456".utf8) + Data([9, 9]) + Data([1, 2, 3, 4, 5, 6])
        data += Data("Proxmark5".utf8) + Data(repeating: 0, count: 90 - 3 - 6 - 2 - 6 - 9)
        func security() throws -> PM5BLESecurity {
            try PM5BLESecurity(reply: PM5Reply(command: PM5Command.bleSecurity, status: 0, reason: 0, payload: data))
        }
        let factory = try security()
        XCTAssertEqual(factory.bondingRequired, true)
        XCTAssertTrue(factory.usesFactoryPasskey)
        data.replaceSubrange(3..<9, with: Data("482913".utf8))
        XCTAssertFalse(try security().usesFactoryPasskey)
    }
}
