import Foundation

/// The PM5 power-save setting is held in RAM and resets to on at restart.
public enum PM5PowerSave {
    public static let command: UInt16 = 0x0180

    public static func get() -> Data { Data() }
    public static func set(_ enabled: Bool) -> Data { Data([enabled ? 1 : 0]) }

    public static func state(_ reply: PM5Reply) throws -> Bool {
        guard reply.command == command, reply.status == 0, reply.payload.count == 1 else {
            throw PM5FeatureError.invalidResponse("The PM5 power-save setting is unavailable.")
        }
        return reply.payload[0] != 0
    }
}

/// The BWM power-save setting is stored on the module.
public enum PM5BWMPowerSave {
    public static let command: UInt16 = 0x0181

    public static func get() -> Data { Data([0]) }
    public static func set(_ enabled: Bool) -> Data { Data([1, enabled ? 1 : 0]) }

    public static func state(_ reply: PM5Reply) throws -> Bool {
        guard reply.command == command, reply.status == 0, reply.payload.count == 1 else {
            throw PM5FeatureError.invalidResponse("The BWM power-save setting is unavailable.")
        }
        return reply.payload[0] != 0
    }
}

public struct PM5BWMWiFiSleep: Equatable {
    public static let command: UInt16 = 0x0182

    public enum Mode: UInt8, CaseIterable {
        case none = 0, minimum = 1, maximum = 2
    }

    public let mode: Mode
    public let wifiOff: Bool

    public static func get() -> Data { Data([0]) }
    public static func set(_ mode: Mode) -> Data { Data([1, mode.rawValue]) }

    public init(reply: PM5Reply) throws {
        let payload = reply.payload
        guard reply.command == Self.command, reply.status == 0, (1...2).contains(payload.count),
              let mode = Mode(rawValue: payload[0]) else {
            throw PM5FeatureError.invalidResponse("The BWM Wi-Fi sleep setting is unavailable.")
        }
        self.mode = mode
        wifiOff = payload.count == 1 || payload[1] == 0xFF
    }
}

public enum PM5BWMCharge {
    public static let command: UInt16 = 0x017A

    /// Always send the explicit state: firmware treats an empty request as enable.
    public static func set(_ enabled: Bool) -> Data { Data([enabled ? 1 : 0]) }

    public static func check(_ reply: PM5Reply) throws {
        guard reply.command == command, reply.status == 0, reply.payload.isEmpty else {
            throw PM5FeatureError.invalidResponse("The BWM did not acknowledge the charging setting.")
        }
    }
}
