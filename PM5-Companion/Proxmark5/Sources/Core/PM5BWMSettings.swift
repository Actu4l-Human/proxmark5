import Foundation

/// RRG CMD_PM5_BWM_AUTOOFF (0x017B), cmdbwm.c and pm3_cmd.h at c1dc5df9e.
/// Payload[0] is the action; the bytes that follow are the setting.
public struct PM5BWMAutoOff: Equatable {
    public static let command: UInt16 = 0x017B
    public static let maximumIdleSeconds: UInt32 = 7 * 24 * 60 * 60

    public let enabled: Bool
    public let idleSeconds: UInt32
    /// False when the module is absent or too old to store the setting.
    public let persisted: Bool
    public let unplugPowersOff: Bool

    /// 0xFF means "keep" for every field. Never send a 1-byte payload: firmware
    /// reads that as the legacy enable flag and changes the setting.
    public static func get() -> Data { Data([0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]) }

    public static func set(enabled: Bool, idleSeconds: UInt32, unplugPowersOff: Bool) throws -> Data {
        guard idleSeconds <= maximumIdleSeconds else { throw PM5FeatureError.invalidLength }
        return Data([0x02, enabled ? 1 : 0] + PM5Wire.le32(idleSeconds) + [unplugPowersOff ? 1 : 0])
    }

    /// bwm_autooff_status_t: enabled, idle_s, idle_now_s, link, ble_live, usb,
    /// usb_seen, persisted, unplug (15 bytes PACKED).
    public init(reply: PM5Reply) throws {
        guard reply.command == Self.command, reply.status == 0, reply.payload.count == 15,
              let idle = PM5Wire.word32(reply.payload, at: 1) else {
            throw PM5FeatureError.invalidResponse("Auto power-off settings are unavailable in this firmware.")
        }
        enabled = reply.payload[0] != 0
        idleSeconds = idle
        persisted = reply.payload[13] != 0
        unplugPowersOff = reply.payload[14] != 0
    }
}
