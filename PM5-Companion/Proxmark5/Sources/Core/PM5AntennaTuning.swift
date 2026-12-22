import Foundation

/// `antenna_tuning_t` on the reviewed PM5 OS: the curve uses the 125 kHz tank;
/// the 134 kHz and configured-frequency readings select their own tank.
public struct PM5AntennaSweep: Equatable, Sendable, Codable {
    public static let command: UInt16 = 0x0400
    private static let measuredDivisors = UInt32(19)...UInt32(255)

    public struct Point: Identifiable, Equatable, Sendable, Codable {
        public let divisor: UInt8
        public let millivolts: UInt32
        public var id: UInt8 { divisor }
        public var frequencyKHz: Double { PM5AntennaSweep.frequencyKHz(divisor: divisor) }
    }

    public let lf134Millivolts: UInt32
    public let lf125Millivolts: UInt32
    public let configuredMillivolts: UInt32
    public let hfMillivolts: UInt32
    public let configuredDivisor: UInt8
    public let peak: Point?
    /// Ascending frequency; indices 0...18 in the firmware's table are unmeasured.
    public let samples: [Point]

    public init(reply: PM5Reply) throws {
        let bytes = reply.payload
        guard reply.command == Self.command, reply.status == 0, bytes.count == 284,
              let lf134 = PM5Wire.word32(bytes, at: 0), let lf125 = PM5Wire.word32(bytes, at: 4),
              let configured = PM5Wire.word32(bytes, at: 8), let high = PM5Wire.word32(bytes, at: 12),
              let peakMillivolts = PM5Wire.word32(bytes, at: 16), let peakDivisor = PM5Wire.word32(bytes, at: 20),
              let divisor = PM5Wire.word32(bytes, at: 24), Self.measuredDivisors.contains(divisor),
              Self.measuredDivisors.contains(peakDivisor) || (peakDivisor == 0 && peakMillivolts == 0) else {
            throw PM5FeatureError.invalidResponse("Invalid PM5 antenna sweep response.")
        }
        lf134Millivolts = lf134
        lf125Millivolts = lf125
        configuredMillivolts = configured
        hfMillivolts = high
        configuredDivisor = UInt8(divisor)
        peak = peakDivisor == 0 ? nil : Point(divisor: UInt8(peakDivisor), millivolts: peakMillivolts)
        samples = Self.measuredDivisors.reversed().map { index in
            Point(divisor: UInt8(index), millivolts: UInt32(bytes[bytes.startIndex + 28 + Int(index)]) << 9)
        }
    }

    public static func frequencyKHz(divisor: UInt8) -> Double { 12000 / (Double(divisor) + 1) }
}

public enum PM5AntennaTuning {
    // The reviewed firmware emits this status before a trailing sample when
    // the hardware button is pressed. Never use that sample as the OFF ack.
    public static let buttonAbortStatus: Int8 = -5

    public enum Operation: UInt8 { case start = 1, sample, off }

    public enum Mode: String, CaseIterable, Hashable, Sendable, Codable {
        case lf125, lf134, hf

        public static let hfCommand: UInt16 = 0x0401
        public static let lfCommand: UInt16 = 0x0402

        private var divisor: UInt8? {
            switch self {
            case .lf125: return 95
            case .lf134: return 88
            case .hf: return nil
            }
        }

        public var command: UInt16 { self == .hf ? Self.hfCommand : Self.lfCommand }

        public func payload(for operation: Operation) -> Data {
            if let divisor { return Data([operation.rawValue, divisor]) }
            return Data([operation.rawValue])
        }

        public func checkAcknowledgement(_ reply: PM5Reply) throws {
            guard reply.command == command, reply.status == 0, reply.payload.isEmpty else {
                throw PM5FeatureError.invalidResponse("Invalid PM5 tuning acknowledgement.")
            }
        }

        public func millivolts(_ reply: PM5Reply) throws -> UInt32 {
            guard reply.command == command, reply.status == 0, reply.payload.count == 4,
                  let value = PM5Wire.word32(reply.payload, at: 0) else {
                throw PM5FeatureError.invalidResponse("Invalid PM5 live antenna reading.")
            }
            return value
        }
    }
}

public struct PM5AntennaRGB: Equatable, Sendable {
    public static let command: UInt16 = 0x0178
    public static let release = Self(red: 0, green: 0, blue: 0)

    public let red: UInt8
    public let green: UInt8
    public let blue: UInt8

    public init(red: UInt8, green: UInt8, blue: UInt8) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    public var payload: Data { Data([red, green, blue]) }

    public static func checkAcknowledgement(_ reply: PM5Reply) throws {
        guard reply.command == command, reply.status == 0, reply.payload.isEmpty else {
            throw PM5FeatureError.invalidResponse("Invalid PM5 antenna LED acknowledgement.")
        }
    }
}
