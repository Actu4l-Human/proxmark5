import Foundation

// PM5 Companion uses a deliberately bounded subset of the official PM5 NG wire
// protocol. Field-level layouts below are derived from RRG proxmark3 at the
// pinned firmware commit 0b9597e8f; links and limitations are in README.md.
public enum PM5Command {
    public static let battery: UInt16 = 0x0184
    public static let bleSecurity: UInt16 = 0x0183
    public static let breakLoop: UInt16 = 0x0118
    public static let capabilities: UInt16 = 0x0112
    public static let hfDropField: UInt16 = 0x0430
    public static let hf15Command: UInt16 = 0x0313
    public static let lfEM410xWatch: UInt16 = 0x021c
    public static let hf14aSimulate: UInt16 = 0x0384
    public static let hf14aSniff: UInt16 = 0x0383
    public static let downloadBigBuf: UInt16 = 0x0207
    public static let downloadedBigBuf: UInt16 = 0x0208
}

public enum PM5FeatureError: Error, LocalizedError, Equatable {
    case invalidHex, invalidLength, invalidResponse(String), memoryAccessDenied, badChecksum
    public var errorDescription: String? {
        switch self {
        case .invalidHex: return "Enter an even number of hexadecimal characters (00–FF)."
        case .invalidLength: return "Unexpected or unsupported payload length."
        case .invalidResponse(let text): return text
        case .memoryAccessDenied:
            return "This tag can’t be written here. It may be locked, protected by a password, or a model this app doesn’t write to."
        case .badChecksum: return "Tag response CRC is invalid."
        }
    }
}

public enum PM5Hex {
    public static func decode(_ input: String) throws -> Data {
        let normalized = input.replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: ":", with: "")
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "\n", with: "")
        guard normalized.count.isMultiple(of: 2), normalized.allSatisfy({ $0.isHexDigit }) else {
            throw PM5FeatureError.invalidHex
        }
        var result = Data()
        var index = normalized.startIndex
        while index < normalized.endIndex {
            let end = normalized.index(index, offsetBy: 2)
            guard let octet = UInt8(normalized[index..<end], radix: 16) else { throw PM5FeatureError.invalidHex }
            result.append(octet)
            index = end
        }
        return result
    }
    public static func encode<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
        bytes.map { String(format: "%02X", $0) }.joined()
    }
}

public struct PM5Battery: Equatable {
    public let isPresent: Bool
    public let gaugeOK: Bool
    public let chargePercent: Int
    public let voltageMillivolts: Int
    public let currentMilliamps: Int
    public let remainingMilliampHours: Int
    public let fullCapacityMilliampHours: Int
    public let designCapacityMilliampHours: Int
    public let temperatureCelsius: Double
    public let chargerFault: Int
    public let chargingState: Int
    public let healthPercent: Int

    // bwm_battery_info_t, 19 bytes PACKED (bool 1 byte on embedded target).
    public init(reply: PM5Reply) throws {
        guard reply.command == PM5Command.battery && reply.status == 0,
              reply.payload.count == 19,
              let soc = PM5Wire.word16(reply.payload, at: 2),
              let volt = PM5Wire.word16(reply.payload, at: 4),
              let current = PM5Wire.word16(reply.payload, at: 6),
              let remain = PM5Wire.word16(reply.payload, at: 8),
              let full = PM5Wire.word16(reply.payload, at: 10),
              let design = PM5Wire.word16(reply.payload, at: 12),
              let temp = PM5Wire.word16(reply.payload, at: 14) else {
            throw PM5FeatureError.invalidResponse("Battery telemetry is unavailable in this firmware")
        }
        isPresent = reply.payload[0] != 0
        gaugeOK = reply.payload[1] != 0
        chargePercent = Int(soc)
        voltageMillivolts = Int(volt)
        currentMilliamps = Int(Int16(bitPattern: current))
        remainingMilliampHours = Int(remain)
        fullCapacityMilliampHours = Int(full)
        designCapacityMilliampHours = Int(design)
        temperatureCelsius = Double(Int16(bitPattern: temp)) / 10
        chargerFault = Int(reply.payload[16])
        chargingState = Int(reply.payload[17])
        healthPercent = Int(reply.payload[18])
    }
}

public struct PM5BLESecurity: Equatable {
    /// Nil means the module firmware did not report this setting (0xFF).
    public let enabled: Bool?
    public let state: Int
    public let bondingRequired: Bool?
    public let address: String
    public let name: String
    /// The reply carries the passkey itself at bytes 3–8. Only this comparison is kept;
    /// the app never displays, stores or logs the digits.
    public let usesFactoryPasskey: Bool

    /// CMD_PM5_BWM_BLE pairing action (0x02), persisted on the module. Requiring
    /// pairing restarts the module's Bluetooth stack and drops a BLE client.
    public static func pairing(_ required: Bool) -> Data { Data([0x02, required ? 1 : 0]) }

    /// CMD_PM5_BWM_BLE key action (0x03): six ASCII digits, persisted on the module.
    public static func passkey(_ digits: String) throws -> Data {
        let bytes = Array(digits.utf8)
        guard bytes.count == 6, bytes.allSatisfy({ (0x30...0x39).contains($0) }) else {
            throw PM5FeatureError.invalidResponse("Enter exactly six digits.")
        }
        guard bytes != Array("123456".utf8) else {
            throw PM5FeatureError.invalidResponse("Choose a passkey other than the factory default 123456.")
        }
        return Data([0x03] + bytes)
    }

    public init(reply: PM5Reply) throws {
        // bwm_ble_status_t: on wire enabled,state,bonding,[six-digit passkey],
        // tx_adv,tx_conn, MAC[6], name[16], bonded count, bonded list.
        guard reply.command == PM5Command.bleSecurity, reply.status == 0,
              reply.payload.count == 90,
              [0, 1, 0xFF].contains(reply.payload[0]),
              [0, 1, 2, 0xFF].contains(reply.payload[1]),
              [0, 1, 0xFF].contains(reply.payload[2]),
              reply.payload[33] <= 8 || reply.payload[33] == 0xFF else { throw PM5FeatureError.invalidLength }
        enabled = reply.payload[0] == 0xFF ? nil : reply.payload[0] == 1
        state = Int(reply.payload[1])
        bondingRequired = reply.payload[2] == 0xFF ? nil : reply.payload[2] == 1
        usesFactoryPasskey = reply.payload[3..<9].elementsEqual("123456".utf8)
        let mac = reply.payload[11..<17]
        address = mac.allSatisfy { $0 == 0xFF } ? "Unknown" : PM5Hex.encode(mac)
        name = String(decoding: reply.payload[17..<33].prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Command payload for 0x0385: flags (u32), timeout (u32), waitUs (u32),
/// len (u16), lenbits (u16), raw RF bytes. CRC on RF is optional per request.
public enum PM5TypeA {
    public static let reader = PM5Wire.Command.iso14aReader
    public static let connect: UInt32 = 1 << 0
    public static let keepField: UInt32 = 1 << 1
    public static let raw: UInt32 = 1 << 3
    public static let appendCRC: UInt32 = 1 << 5
    public static let noRATS: UInt32 = 1 << 9
    public static let clearTrace: UInt32 = 1 << 17

    public static func command(flags: UInt32, bytes: Data = Data()) throws -> Data {
        guard bytes.count <= 2048 - 16 else { throw PM5FeatureError.invalidLength }
        var payload = Data(PM5Wire.le32(flags))
        payload.append(contentsOf: [UInt8](repeating: 0, count: 8))
        payload.append(contentsOf: PM5Wire.le16(UInt16(bytes.count)))
        payload.append(contentsOf: [0, 0]) // lenbits=0
        payload.append(bytes)
        return payload
    }

    public static func select(keep: Bool = false) throws -> Data {
        try command(flags: connect | noRATS | clearTrace | (keep ? keepField : 0))
    }

    public static func exchange(_ rawBytes: Data, keep: Bool = true) throws -> Data {
        try command(flags: raw | appendCRC | (keep ? keepField : 0), bytes: rawBytes)
    }

    public static func readFourPages(from startPage: UInt8) throws -> Data {
        try exchange(Data([0x30, startPage]))
    }

    public static func getVersion() throws -> Data { try exchange(Data([0x60])) }

    /// The caller must validate the specific tag and page with PM5Type2Memory.validateWrite.
    public static func writeUserPage(_ page: UInt8, data: Data) throws -> Data {
        guard (4...225).contains(page), data.count == 4 else { throw PM5FeatureError.memoryAccessDenied }
        return try exchange(Data([0xA2, page]) + data)
    }

    /// The read-only marking and the lock bits. The tag can only add bits here, never clear them.
    static func writeLockPage(_ page: Int, data: Data, model: PM5NTAGModel) throws -> Data {
        guard [2, 3, model.dynamicLockPage].contains(page), data.count == 4 else { throw PM5FeatureError.memoryAccessDenied }
        return try exchange(Data([0xA2, UInt8(page)]) + data)
    }
}

public struct PM5TypeAResponse: Equatable {
    public let selection: UInt8
    public let bytes: Data
    public init(reply: PM5Reply) throws {
        guard reply.command == PM5TypeA.reader, reply.status == 0,
              reply.payload.count >= 4,
              let byteCount = PM5Wire.word16(reply.payload, at: 0),
              Int(byteCount) == reply.payload.count - 4 else {
            throw PM5FeatureError.invalidResponse("Malformed ISO 14443-A RF response")
        }
        selection = reply.payload[2]
        bytes = Data(reply.payload.dropFirst(4).prefix(Int(byteCount)))
    }

    public func type2Version() throws -> Data {
        guard selection == 0, bytes.count == 10, PM5Wire.crcA(Array(bytes)) == 0 else {
            throw PM5FeatureError.invalidResponse("GET_VERSION must return 8 bytes and a valid CRC-A")
        }
        return Data(bytes.prefix(8))
    }

    func type2Signature() throws -> Data {
        guard selection == 0, bytes.count == 34, PM5Wire.crcA(Array(bytes)) == 0 else {
            throw PM5FeatureError.invalidResponse("READ_SIG must return 32 bytes and a valid CRC-A")
        }
        return Data(bytes.prefix(32))
    }

    public func type2ReadData() throws -> Data {
        guard selection == 0, bytes.count == 18, PM5Wire.crcA(Array(bytes)) == 0 else {
            throw PM5FeatureError.invalidResponse("Type 2 READ must return 16 bytes and a valid CRC-A")
        }
        return Data(bytes.prefix(16))
    }

    public func type2WriteAccepted() throws -> Bool {
        // Short 4-bit ACK of 0xA often arrives as 1 byte without CRC.
        // Never interpret an unrecognized response as success.
        guard selection == 0, bytes.count == 1 else { throw PM5FeatureError.invalidResponse("Unrecognized Type 2 write reply") }
        return bytes[0] & 0x0F == 0x0A
    }
}

/// ISO15693 is CRC-16/X-25 over the RF packet, transmitted low-byte first.
public enum PM5TypeV {
    public static func crc(_ bytes: Data) -> UInt16 {
        var result: UInt16 = 0xFFFF
        for value in bytes {
            result ^= UInt16(value)
            for _ in 0..<8 {
                result = (result & 1) != 0 ? (result >> 1) ^ 0x8408 : result >> 1
            }
        }
        return ~result
    }

    public static func packet(_ frame: Data, keep: Bool = false, connect: Bool = true, longWait: Bool = false) throws -> Data {
        // Firmware inspects raw[0] and raw[1], even when it receives a short frame.
        guard frame.count >= 2 && frame.count <= 2048 - 5 else { throw PM5FeatureError.invalidLength }
        let crcValue = crc(frame)
        var payload = Data([0x00])
        // ISO15_CONNECT (bit0), HIGH_SPEED (bit4), READ_RESPONSE (bit5), optional NO_DISCONNECT.
        payload[0] = (connect ? 0x01 : 0) | 0x10 | 0x20 | (keep ? 0x02 : 0) | (longWait ? 0x40 : 0)
        payload.append(contentsOf: PM5Wire.le16(UInt16(frame.count + 2)))
        payload.append(frame)
        payload.append(contentsOf: PM5Wire.le16(crcValue))
        return payload
    }

    public static func inventory() throws -> Data {
        // single subcarrier + fast data + inventory + one slot
        try packet(Data([0x26, 0x01, 0x00]))
    }

    public static func readBlock(_ block: UInt8, uidLSB: Data) throws -> Data {
        guard uidLSB.count == 8 else { throw PM5FeatureError.invalidLength }
        return try packet(Data([0x22, 0x20]) + uidLSB + Data([block]))
    }

    public static func getSystemInfo(uidLSB: Data) throws -> Data {
        guard uidLSB.count == 8 else { throw PM5FeatureError.invalidLength }
        return try packet(Data([0x22, 0x2B]) + uidLSB)
    }

    public static func writeBlock(_ block: UInt8, uidLSB: Data, contents: Data) throws -> Data {
        guard uidLSB.count == 8, (1...32).contains(contents.count) else { throw PM5FeatureError.invalidLength }
        let uid = Array(uidLSB)
        // Match hf 15 wrbl: TI tags need OPTION so the firmware sends an EOF
        // after programming, then waits for the response (cmdhf15.c:3125).
        let flags: UInt8 = uid[7] == 0xE0 && uid[6] == 0x07 ? 0x62 : 0x22
        return try packet(Data([flags, 0x21]) + uidLSB + Data([block]) + contents, longWait: true)
    }

    public static func validatedRF(_ reply: PM5Reply) throws -> Data {
        guard reply.command == PM5Command.hf15Command && reply.status == 0,
              reply.payload.count >= 3 else { throw PM5FeatureError.invalidResponse("ISO 15693 did not respond") }
        let bytes = reply.payload
        guard crc(Data(bytes.dropLast(2))) == PM5Wire.word16(bytes, at: bytes.count - 2) else {
            throw PM5FeatureError.badChecksum
        }
        if bytes[0] & 1 != 0 {
            guard bytes.count == 4 else { throw PM5FeatureError.invalidLength }
            throw PM5FeatureError.invalidResponse("ISO 15693 tag error 0x\(String(format: "%02X", bytes[1]))")
        }
        guard bytes[0] & 0xFE == 0 else {
            throw PM5FeatureError.invalidResponse("Unsupported ISO 15693 response flags")
        }
        return Data(bytes.dropLast(2))
    }
}

public struct PM5TypeVTag: Equatable {
    public let uid: String
    public let uidOnWire: Data
    public let dsfid: UInt8
    public init(reply: PM5Reply) throws {
        let response = try PM5TypeV.validatedRF(reply)
        guard response.count == 10 else { throw PM5FeatureError.invalidLength }
        dsfid = response[1]
        uidOnWire = Data(response[2..<10])
        uid = PM5Hex.encode(uidOnWire.reversed())
    }
}

public struct PM5TypeVSystemInfo: Equatable {
    public let blocks: Int
    public let bytesPerBlock: Int
    public let uidOnWire: Data
    public init(reply: PM5Reply) throws {
        let bytes = try PM5TypeV.validatedRF(reply)
        guard bytes.count >= 10, bytes[1] & 0x04 != 0, bytes[1] & 0xF0 == 0 else {
            throw PM5FeatureError.invalidResponse("ISO 15693 card does not report memory size")
        }
        let options = bytes[1]
        var pos = 10 // flags, infoflags, uid[8]
        if options & 0x01 != 0 { pos += 1 } // DSFID
        if options & 0x02 != 0 { pos += 1 } // AFI
        guard bytes.count == pos + 2 + (options & 0x08 != 0 ? 1 : 0) else { throw PM5FeatureError.invalidLength }
        blocks = Int(bytes[pos]) + 1
        bytesPerBlock = Int(bytes[pos+1] & 0x1F) + 1
        guard blocks > 0, blocks <= 256, bytesPerBlock > 0, blocks * bytesPerBlock <= 8192 else {
            throw PM5FeatureError.invalidLength
        }
        uidOnWire = Data(bytes[2..<10])
    }
}

public struct PM5Type2Memory: Equatable {
    public let pages: Int
    public let userBytes: Int
    public let isWritable: Bool
    private let staticLocks: UInt16
    public init(first16: Data) throws {
        let first16 = Data(first16) // Rebase Data slices before positional indexing.
        guard first16.count == 16 else { throw PM5FeatureError.invalidLength }
        // NFC Forum Type 2 CC lives at page 3; 0xE1 indicates NDEF mapping.
        guard first16[12] == 0xE1 else {
            throw PM5FeatureError.invalidResponse("This card has no recognizable NFC Type 2 Capability Container")
        }
        guard first16[13] >> 4 == 1, first16[15] >> 4 == 0 else {
            throw PM5FeatureError.invalidResponse("Unsupported Type 2 mapping version or read access conditions")
        }
        let bytes = Int(first16[14]) * 8
        guard bytes >= 8, bytes <= 888, bytes.isMultiple(of: 4) else {
            throw PM5FeatureError.invalidResponse("Unreasonable NFC Type 2 memory capacity")
        }
        userBytes = bytes
        pages = 4 + bytes / 4
        isWritable = first16[15] & 0x0F == 0
        staticLocks = UInt16(first16[10]) | UInt16(first16[11]) << 8
    }

    /// lockAndConfig is the 16-byte READ starting at the model's dynamic lock page.
    public func validateWrite(page: Int, model: PM5NTAGModel?, lockAndConfig: Data?) throws {
        // A single legacy page write can use the static lock map alone. When a
        // layout is supplied, AUTH0 applies to low pages as well as high ones.
        if model == nil, lockAndConfig == nil { return try validateUserWrite(page: page) }
        guard isWritable, let model, userBytes == Int(model.capacityByte) * 8,
              model.userPages.contains(page), let bytes = lockAndConfig, bytes.count == 16,
              page < Int(bytes[bytes.startIndex + 7]) else {
            throw PM5FeatureError.memoryAccessDenied
        }
        if page <= 15 { return try validateUserWrite(page: page) }
        let bit = (page - 16) / model.pagesPerDynamicLockBit
        guard bytes[bytes.startIndex + bit / 8] & (1 << (bit % 8)) == 0 else {
            throw PM5FeatureError.memoryAccessDenied
        }
    }
    /// Static lock mapping: pinned cmdhfmfu.c:3358–3435.
    public func validateUserWrite(page: Int) throws {
        guard isWritable, (4...15).contains(page), page < pages,
              staticLocks & (UInt16(1) << page) == 0 else {
            throw PM5FeatureError.memoryAccessDenied
        }
    }
}

public struct PM5NDEFRecord: Equatable, Identifiable {
    public let id: Int
    public let type: String
    public let value: String
}

public enum PM5NDEF {
    static let prefixes = ["", "http://www.", "https://www.", "http://", "https://", "tel:", "mailto:",
                    "ftp://anonymous:anonymous@", "ftp://ftp.", "ftps://", "sftp://", "smb://", "nfs://",
                    "ftp://", "dav://", "news:", "telnet://", "imap:", "rtsp://", "urn:", "pop:",
                    "sip:", "sips:", "tftp:", "btspp://", "btl2cap://", "btgoep://", "tcpobex://",
                    "irdaobex://", "file://", "urn:epc:id:", "urn:epc:tag:", "urn:epc:pat:",
                    "urn:epc:raw:", "urn:epc:", "urn:nfc:"]

    /// The records in the memory of user pages (starting at 4).
    public static func parseType2(_ data: Data) throws -> [PM5NDEFRecord] {
        try type2Message(data).map(parseMessage) ?? []
    }

    /// The raw message in the memory of user pages. Nil when there is no NDEF TLV, empty when it holds nothing.
    static func type2Message(_ data: Data) throws -> Data? {
        let octets = Array(data)
        var pos = 0
        while pos < octets.count {
            let type = octets[pos]; pos += 1
            if type == 0x00 { continue }
            if type == 0xFE { break }
            guard pos < octets.count else { throw PM5FeatureError.invalidLength }
            var length = Int(octets[pos]); pos += 1
            if length == 0xFF {
                guard pos + 2 <= octets.count else { throw PM5FeatureError.invalidLength }
                length = Int(octets[pos]) << 8 | Int(octets[pos+1]); pos += 2
            }
            guard length >= 0 && length <= octets.count - pos else { throw PM5FeatureError.invalidLength }
            if type == 0x03 { return Data(octets[pos..<pos+length]) }
            pos += length
        }
        return nil
    }

    public static func parseMessage(_ message: Data) throws -> [PM5NDEFRecord] {
        let b = Array(message)
        if b.isEmpty { return [] } // Empty NDEF TLV on an initialized Type 2 tag.
        var p = 0
        var records: [PM5NDEFRecord] = []
        var ended = false
        while p < b.count {
            guard records.count < 64 else { throw PM5FeatureError.invalidResponse("Too many NDEF records") }
            guard p + 2 <= b.count else { throw PM5FeatureError.invalidLength }
            let header = b[p]; p += 1
            guard (header & 0x80 != 0) == records.isEmpty else {
                throw PM5FeatureError.invalidResponse("Invalid NDEF message-begin flag")
            }
            let typeLength = Int(b[p]); p += 1
            let short = header & 0x10 != 0
            let hasID = header & 0x08 != 0
            guard header & 0x20 == 0 else { throw PM5FeatureError.invalidResponse("Chunked NDEF records not supported") }
            let payloadLength: Int
            if short {
                guard p < b.count else { throw PM5FeatureError.invalidLength }
                payloadLength = Int(b[p]); p += 1
            } else {
                guard p + 4 <= b.count else { throw PM5FeatureError.invalidLength }
                payloadLength = Int(b[p]) << 24 | Int(b[p+1]) << 16 | Int(b[p+2]) << 8 | Int(b[p+3]); p += 4
            }
            let idLength: Int
            if hasID {
                guard p < b.count else { throw PM5FeatureError.invalidLength }
                idLength = Int(b[p]); p += 1
            } else { idLength = 0 }
            guard typeLength + idLength + payloadLength <= b.count - p else { throw PM5FeatureError.invalidLength }
            let tnf = header & 0x07
            guard tnf <= 5,
                  tnf != 0 || (typeLength == 0 && idLength == 0 && payloadLength == 0 && !hasID),
                  tnf != 5 || typeLength == 0 else {
                throw PM5FeatureError.invalidResponse("Unsupported or malformed NDEF type-name format")
            }
            let typeData = Data(b[p..<p+typeLength]); p += typeLength + idLength
            let content = Data(b[p..<p+payloadLength]); p += payloadLength
            let rawType = String(decoding: typeData, as: UTF8.self)
            var value = PM5Hex.encode(content)
            if tnf == 1 && rawType == "T" {
                guard !content.isEmpty, content[0] & 0x40 == 0 else { throw PM5FeatureError.invalidLength }
                let langSize = Int(content[0] & 0x3F)
                guard content.count >= 1 + langSize else { throw PM5FeatureError.invalidLength }
                let text = Data(content.dropFirst(1 + langSize))
                let encoding: String.Encoding
                if content[0] & 0x80 == 0 {
                    encoding = .utf8
                } else {
                    guard text.count.isMultiple(of: 2) else { throw PM5FeatureError.invalidLength }
                    let hasBOM = text.starts(with: [0xFE, 0xFF]) || text.starts(with: [0xFF, 0xFE])
                    encoding = hasBOM ? .utf16 : .utf16BigEndian
                }
                guard let decoded = String(data: text, encoding: encoding) else {
                    throw PM5FeatureError.invalidResponse("Invalid NDEF text encoding")
                }
                value = decoded
            } else if tnf == 1 && rawType == "U" {
                guard !content.isEmpty else { throw PM5FeatureError.invalidLength }
                let code = Int(content[0])
                guard code < prefixes.count, let suffix = String(data: Data(content.dropFirst()), encoding: .utf8) else {
                    throw PM5FeatureError.invalidResponse("Invalid NDEF URI encoding")
                }
                value = prefixes[code] + suffix
            } else if tnf == 2 && rawType == wifiType, let network = wifiNetworkName(content) {
                value = "Wi-Fi network “\(network)”"
            }
            records.append(PM5NDEFRecord(id: records.count, type: rawType, value: value))
            if header & 0x40 != 0 {
                guard p == b.count else { throw PM5FeatureError.invalidResponse("Trailing data after NDEF message end") }
                ended = true
                break
            }
        }
        guard ended else { throw PM5FeatureError.invalidResponse("NDEF message is missing its final record") }
        return records
    }
}

public enum PM5Emulation {
    public static func hf14aFromEmulatorMemory(tagType: UInt8) throws -> Data {
        guard tagType == 2 || tagType == 7 else { throw PM5FeatureError.invalidLength }
        return Data([tagType]) + Data(count: 68)
    }

    /// RRG client/src/cmdhf14a.c PACKED 69-byte command (type, flags, uid,
    /// exitAfter, rats[20], auth lengths, auth data, mirror bool).
    public static func hf14a(tagType: UInt8, uid: Data, stopAfterReads: UInt8 = 0) throws -> Data {
        guard (1...15).contains(Int(tagType)), [4,7,10].contains(uid.count) else {
            throw PM5FeatureError.invalidLength
        }
        guard uid.contains(where: { $0 != 0 }) else {
            throw PM5FeatureError.invalidResponse("An all-zero UID selects existing emulator memory in this firmware. Enter a nonzero test UID.")
        }
        let flags: UInt16 = uid.count == 4 ? 0x0010 : uid.count == 7 ? 0x0020 : 0x0030
        var payload = Data([tagType])
        payload.append(contentsOf: PM5Wire.le16(flags))
        payload.append(uid)
        payload.append(contentsOf: [UInt8](repeating: 0, count: 10 - uid.count))
        payload.append(stopAfterReads)
        payload.append(contentsOf: [UInt8](repeating: 0, count: 20 + 2 + 16 + 16 + 1))
        return payload
    }
}

/// The final CMD_DOWNLOAD_BIGBUF response has an 8-byte download_done_t
/// payload. Matching the opcode alone is not evidence a trace was transferred.
public struct PM5DownloadReceipt: Equatable {
    public let bytesSent: Int
    public let reportedTraceLength: Int

    public init(reply: PM5Reply, requestedBytes: Int) throws {
        guard reply.command == PM5Command.downloadBigBuf,
              reply.status == 0, reply.payload.count == 8,
              let sent = PM5Wire.word32(reply.payload, at: 0),
              let trace = PM5Wire.word32(reply.payload, at: 4),
              requestedBytes > 0, requestedBytes <= PM5Trace.maximumCaptureBytes,
              sent == requestedBytes, trace <= PM5Trace.maximumCaptureBytes else {
            throw PM5FeatureError.invalidResponse("Trace transfer completion is invalid or incomplete")
        }
        bytesSent = Int(sent)
        reportedTraceLength = Int(trace)
    }
}

/// BigBuf download protocol: all chunks are indexed by offset and the completion
/// frame reports bytesSent and traceLen. Reject overlap, holes and oversized data.
public struct PM5ChunkBuffer {
    public private(set) var data: Data
    private var filled: [Bool]
    public let count: Int
    public private(set) var bytesReceived: Int = 0
    public init(byteCount: Int) throws {
        guard byteCount > 0 && byteCount <= PM5Trace.maximumCaptureBytes else { throw PM5FeatureError.invalidLength }
        count = byteCount
        data = Data(repeating: 0, count: byteCount)
        filled = [Bool](repeating: false, count: byteCount)
    }
    public mutating func ingest(_ response: PM5Reply) throws {
        guard response.command == PM5Command.downloadedBigBuf, response.status == 0,
              response.payload.count >= 5,
              let startValue = PM5Wire.word32(response.payload, at: 0) else {
            throw PM5FeatureError.invalidResponse("Invalid BigBuf chunk")
        }
        let start = Int(startValue)
        let chunk = response.payload.dropFirst(4)
        guard start < count, chunk.count <= count-start else { throw PM5FeatureError.invalidLength }
        guard !filled[start..<start+chunk.count].contains(true) else {
            throw PM5FeatureError.invalidResponse("Overlapping BigBuf chunks")
        }
        for (offset, value) in chunk.enumerated() {
            data[start+offset] = value
            filled[start+offset] = true
        }
        bytesReceived += chunk.count
    }
    public func completed() throws -> Data {
        guard bytesReceived == count else { throw PM5FeatureError.invalidResponse("BigBuf download has missing bytes") }
        return data
    }
}

public struct PM5TraceRecord: Equatable, Identifiable, Sendable {
    public let id: Int
    public let timestamp: UInt32
    public let duration: UInt16
    public let fromTag: Bool
    public let frame: Data
    /// Stored parity bytes; zero-filled by firmware when parity is unavailable.
    /// Other trace protocols can repurpose this field (e.g. LogTraceBits).
    public let parity: Data
}

public enum PM5Trace {
    /// Application allocation limit, not the PM5's dynamically allocated BigBuf size.
    public static let maximumCaptureBytes = 1_048_576
    public static func request(start: UInt32 = 0, count: UInt32) -> Data {
        Data(PM5Wire.le32(start) + PM5Wire.le32(count))
    }
    public static func decode(_ buffer: Data, checkCancellation: () throws -> Void = {}) throws -> [PM5TraceRecord] {
        try checkCancellation()
        guard buffer.count <= maximumCaptureBytes else { throw PM5FeatureError.invalidLength }
        let buffer = Data(buffer)
        var cursor = 0
        var list: [PM5TraceRecord] = []
        while cursor + 8 <= buffer.count {
            try checkCancellation()
            guard let stamp = PM5Wire.word32(buffer, at: cursor),
                  let duration = PM5Wire.word16(buffer, at: cursor + 4),
                  let packed = PM5Wire.word16(buffer, at: cursor + 6) else { break }
            let n = Int(packed & 0x7fff)
            if n == 0 {
                // Firmware LogTrace rejects empty frames. Only an all-zero tail
                // is padding; it must never become artificial empty records.
                guard try !containsNonzero(buffer, from: cursor, checkCancellation: checkCancellation) else {
                    throw PM5FeatureError.invalidResponse("Empty trace record at \(cursor)")
                }
                cursor = buffer.count
                break
            }
            let parityBytes = (n + 7) / 8
            guard cursor + 8 + n + parityBytes <= buffer.count else {
                throw PM5FeatureError.invalidResponse("Trace record truncated at \(cursor)")
            }
            let payload = Data(buffer[cursor+8..<cursor+8+n])
            let parity = Data(buffer[cursor+8+n..<cursor+8+n+parityBytes])
            list.append(PM5TraceRecord(id: list.count, timestamp: stamp,
                                       duration: duration, fromTag: packed & 0x8000 != 0, frame: payload, parity: parity))
            cursor += 8 + n + parityBytes
        }
        // A partially decoded frame is not a complete capture. Zero padding at
        // the tail is acceptable because BigBuf trace buffers can be aligned.
        if try cursor < buffer.count && containsNonzero(buffer, from: cursor, checkCancellation: checkCancellation) {
            throw PM5FeatureError.invalidResponse("Unparsed nonzero trace bytes at offset \(cursor)")
        }
        try checkCancellation()
        return list
    }

    private static func containsNonzero(_ buffer: Data, from start: Int,
                                        checkCancellation: () throws -> Void) throws -> Bool {
        for index in start..<buffer.count {
            if index % 1024 == 0 { try checkCancellation() }
            if buffer[index] != 0 { return true }
        }
        return false
    }
}

public enum PM5LFTagParser {
    /// Anchored to the firmware's labeled debug lines so longer hex runs
    /// (EM410x XL 22-hex identifiers) never yield a wrong-ID suffix.
    /// Precompiled once; `410x tag` and `TAG ID` share the redactor's grammar.
    private static let idPattern = try! NSRegularExpression(
        pattern: "(?i)EM[ \\t-]*(?:410x[ \\t]+tag|(?:XL[ \\t]+)?TAG[ \\t]+ID)[ \\t]*[:=]?[ \\t]*(?:0x)?([0-9A-F]{10})(?![0-9A-F])")

    public static func em410xID(_ debugString: String) -> String? {
        // Only parse lines clearly identifying an EM/EM410x tag, not incidental hex.
        guard debugString.range(of: "EM[\\s-]*410[xX]?", options: [.regularExpression, .caseInsensitive]) != nil ||
              debugString.range(of: "EM Tag", options: .caseInsensitive) != nil else { return nil }
        let range = NSRange(debugString.startIndex..., in: debugString)
        guard let match = idPattern.firstMatch(in: debugString, range: range),
              let bytes = Range(match.range(at: 1), in: debugString) else { return nil }
        return String(debugString[bytes]).uppercased()
    }
}
