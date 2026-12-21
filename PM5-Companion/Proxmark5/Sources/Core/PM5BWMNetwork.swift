import Foundation

/// BWM OTA wire layout from RRG c1dc5df9e, cmdbwm.c and pm3_cmd.h.
/// The app only uploads over Wi-Fi; upstream BLE handling depends on the initiating link.
public enum PM5BWMFirmware {
    public static let command: UInt16 = 0x017E
    public static let maximumImageBytes = 4 * 1024 * 1024
    public static let maximumChunk = 2048
    public static let legacyChunk = 240
    public static let overflowStatus: Int8 = -9
    public static let begin: UInt8 = 0
    public static let write: UInt8 = 1
    public static let end: UInt8 = 2
    public static let abort: UInt8 = 3
    public static let version: UInt8 = 4

    public struct Image: Equatable, Sendable {
        public let bytes: Data
        public let version: String

        public init(bytes: Data) throws {
            let data = Data(bytes)
            // Check the full 256-byte app descriptor, not just the image header.
            guard (288...maximumImageBytes).contains(data.count),
                  data[0] == 0xE9, (1...16).contains(data[1]),
                  PM5Wire.word16(data, at: 12) == 0x000C,
                  PM5Wire.word32(data, at: 32) == 0xABCD5432 else {
                throw PM5FeatureError.invalidResponse("Choose an ESP32-C2 application .bin image for the BWM (maximum 4 MiB). Main PM5 firmware and merged flash images are not supported.")
            }
            self.bytes = data
            version = String(decoding: data[48..<80].prefix { $0 != 0 }, as: UTF8.self)
        }
    }

    public static func beginPayload(byteCount: Int) throws -> Data {
        guard (288...maximumImageBytes).contains(byteCount) else { throw PM5FeatureError.invalidLength }
        return Data([begin] + PM5Wire.le32(UInt32(byteCount)))
    }

    public static func chunk(_ image: Image, offset: Int, maximumPayload: Int, limit: Int = maximumChunk) throws -> Data {
        guard maximumPayload > 1, maximumPayload <= PM5Wire.maximumPayload, (1...maximumChunk).contains(limit),
              offset >= 0, offset < image.bytes.count else { throw PM5FeatureError.invalidLength }
        let count = min(limit, maximumPayload - 1, image.bytes.count - offset)
        return Data([write]) + image.bytes[offset..<(offset + count)]
    }

    public static func runningVersion(_ reply: PM5Reply) throws -> String {
        guard reply.command == command, reply.status == 0,
              !reply.payload.isEmpty, reply.payload.count <= 64,
              let value = String(data: Data(reply.payload.prefix { $0 != 0 }), encoding: .utf8),
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw PM5FeatureError.invalidResponse("BWM firmware version is unavailable.")
        }
        return value
    }

    /// An overflow on the initial WRITE is rejected by the OS before reaching the BWM.
    /// Never replay an ambiguous WRITE: the module appends bytes without request IDs.
    @MainActor
    public static func upload(_ image: Image, maximumPayload: Int,
                              request: (Data, TimeInterval) async throws -> PM5Reply,
                              progress: (Int) -> Void,
                              finalizing: () -> Void) async throws {
        guard (5...PM5Wire.maximumPayload).contains(maximumPayload) else { throw PM5FeatureError.invalidLength }
        func check(_ reply: PM5Reply) throws {
            guard reply.command == command, reply.status == 0, reply.payload.isEmpty else {
                throw PM5FeatureError.invalidResponse("BWM update rejected (status \(reply.status)). Reconnect and restart the complete upload.")
            }
        }
        try Task.checkCancellation()
        try check(await request(beginPayload(byteCount: image.bytes.count), 75))
        var sent = 0
        var limit = maximumChunk
        while sent < image.bytes.count {
            try Task.checkCancellation()
            let payload = try chunk(image, offset: sent, maximumPayload: maximumPayload, limit: limit)
            let reply = try await request(payload, 25)
            if reply.command == command, reply.status == overflowStatus, sent == 0, limit > legacyChunk {
                limit = legacyChunk
                continue
            }
            try check(reply)
            sent += payload.count - 1
            progress(sent)
        }
        try Task.checkCancellation()
        finalizing()
        try check(await request(Data([end]), 30))
    }
}

/// RRG CMD_PM5_BWM_WIFI (0x017C). This configures the ESP32 via the already
/// established PM5 connection; it does not establish a direct network socket.
///
/// The stock BWM BLE link is unencrypted. Call this over BLE only on a trusted
/// local radio environment; never persist or log the supplied Wi-Fi password.
public enum PM5BWMNetwork {
    public static let command: UInt16 = 0x017C
    public static let defaultPort: UInt16 = 18888
    public static let defaultHostname = "Proxmark5"

    public enum NetworkError: LocalizedError, Equatable {
        case invalidSSID
        case invalidPassword
        case invalidHostname
        case invalidPort
        case malformedResponse
        case unexpectedResponse

        public var errorDescription: String? {
            switch self {
            case .invalidSSID: "Wi-Fi SSID must be 1–32 UTF-8 bytes with no NUL characters."
            case .invalidPassword: "Wi-Fi password must be empty (open network) or 8–63 bytes with no NUL characters."
            case .invalidHostname: "BWM hostname must be 1–32 printable ASCII characters."
            case .invalidPort: "Wi-Fi TCP port must be between 1 and 65535."
            case .malformedResponse: "BWM returned malformed Wi-Fi status data."
            case .unexpectedResponse: "Unexpected BWM Wi-Fi command response."
            }
        }
    }

    /// Payload layout from RRG's `pm5 bwm wifi` command:
    /// [action=0][port little-endian u16][SSID NUL][password NUL][hostname NUL].
    /// Payload contains plaintext Wi-Fi credentials in volatile memory only.
    public static func start(ssid: String,
                             password: String,
                             port: UInt16 = defaultPort,
                             hostname: String = defaultHostname) throws -> Data {
        let ssidBytes = Array(ssid.utf8)
        let passwordBytes = Array(password.utf8)
        let hostBytes = Array(hostname.utf8)
        guard (1...32).contains(ssidBytes.count), !ssidBytes.contains(0) else { throw NetworkError.invalidSSID }
        guard passwordBytes.isEmpty || (8...63).contains(passwordBytes.count),
              !passwordBytes.contains(0) else { throw NetworkError.invalidPassword }
        guard port > 0 else { throw NetworkError.invalidPort }
        guard (1...32).contains(hostBytes.count),
              hostBytes.allSatisfy({ $0 >= 0x21 && $0 <= 0x7E }) else { throw NetworkError.invalidHostname }
        var bytes: [UInt8] = [0]
        bytes.append(contentsOf: PM5Wire.le16(port))
        bytes.append(contentsOf: ssidBytes)
        bytes.append(0)
        bytes.append(contentsOf: passwordBytes)
        bytes.append(0)
        bytes.append(contentsOf: hostBytes)
        bytes.append(0)
        return Data(bytes)
    }


    public static func status() -> Data { Data([2]) }
    public static func stop() -> Data { Data([1]) }
}

public struct PM5BWMNetworkStatus: Equatable {
    public let state: UInt8
    public let address: String?
    public let isUDP: Bool?

    public var stateDescription: String {
        switch state {
        case 0xFF: return "Disabled"
        case 0: return "Disconnected"
        case 1: return "Connecting"
        case 2: return "Connected"
        case 3: return "Reconnecting"
        case 4: return "Stopped"
        default: return "Unknown (\(state))"
        }
    }

    public init(reply: PM5Reply) throws {
        guard reply.command == PM5BWMNetwork.command, reply.status == 0 else {
            throw PM5BWMNetwork.NetworkError.unexpectedResponse
        }
        guard (5...6).contains(reply.payload.count) else { throw PM5BWMNetwork.NetworkError.malformedResponse }
        isUDP = reply.payload.count == 6 ? reply.payload[5] != 0 : nil
        state = reply.payload[0]
        let octets = reply.payload[1...4]
        let ip = octets.map(String.init).joined(separator: ".")
        address = state == 2 && ip != "0.0.0.0" ? ip : nil
    }
}
