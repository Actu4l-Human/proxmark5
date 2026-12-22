import Foundation

public enum PM5NDEFContent: Equatable, Sendable {
    case uri(String), text(String), wifi(PM5WiFiNetwork)
}

public struct PM5WiFiNetwork: Equatable, Sendable {
    public let name: String
    /// Nil for an open network.
    public let password: String?

    public init(name: String, password: String?) {
        self.name = name
        self.password = password
    }
}

extension PM5NDEF {
    public static let wifiType = "application/vnd.wfa.wsc"

    public static func encodeMessage(_ content: PM5NDEFContent) throws -> Data {
        let value: String
        switch content {
        case .uri(let string), .text(let string): value = string
        case .wifi(let network): value = network.name
        }
        guard (1...2048).contains(value.utf8.count) else { throw PM5FeatureError.invalidLength }

        let format: UInt8 // 1: NFC Forum type, 2: media type
        let type: Data
        var payload: Data
        switch content {
        case .uri:
            (format, type) = (1, Data([0x55]))
            var code = 0
            for (index, prefix) in prefixes.enumerated() where prefix.count > prefixes[code].count && value.hasPrefix(prefix) {
                code = index
            }
            payload = Data([UInt8(code)])
            payload.append(contentsOf: value.utf8.dropFirst(prefixes[code].utf8.count))
        case .text:
            (format, type) = (1, Data([0x54]))
            payload = Data([2, 0x65, 0x6E])
            payload.append(contentsOf: value.utf8)
        case .wifi(let network):
            (format, type) = (2, Data(wifiType.utf8))
            payload = try wifiCredential(network)
        }
        var message: Data
        if payload.count <= 255 {
            message = Data([0xD0 | format, UInt8(type.count), UInt8(payload.count)])
        } else {
            message = Data([0xC0 | format, UInt8(type.count), 0, 0, UInt8(payload.count >> 8), UInt8(truncatingIfNeeded: payload.count)])
        }
        message.append(type)
        message.append(payload)
        return message
    }

    /// One Wi-Fi Simple Configuration credential, with the attributes Android reads from a tag.
    private static func wifiCredential(_ network: PM5WiFiNetwork) throws -> Data {
        guard network.name.utf8.count <= 32, network.password.map({ (8...64).contains($0.utf8.count) }) ?? true else {
            throw PM5FeatureError.invalidLength
        }
        func attribute(_ id: UInt16, _ value: Data) -> Data {
            Data([UInt8(id >> 8), UInt8(truncatingIfNeeded: id), UInt8(value.count >> 8), UInt8(truncatingIfNeeded: value.count)]) + value
        }
        var credential = attribute(0x1026, Data([1])) + attribute(0x1045, Data(network.name.utf8))
        credential += attribute(0x1003, Data([0, network.password == nil ? 0x01 : 0x20])) // open or WPA2-Personal
        credential += attribute(0x100F, Data([0, network.password == nil ? 0x01 : 0x08])) // none or AES
        // Android rejects an open network that carries a key.
        if let password = network.password { credential += attribute(0x1027, Data(password.utf8)) }
        credential += attribute(0x1020, Data(repeating: 0xFF, count: 6))
        return attribute(0x100E, credential)
    }

    /// The network a Wi-Fi record is for. Its password stays out of the result.
    static func wifiNetworkName(_ payload: Data) -> String? {
        func value(of wanted: Int, in data: Data) -> Data? {
            let bytes = Array(data)
            var position = 0
            while position + 4 <= bytes.count {
                let id = Int(bytes[position]) << 8 | Int(bytes[position + 1])
                let length = Int(bytes[position + 2]) << 8 | Int(bytes[position + 3])
                position += 4
                guard length <= bytes.count - position else { return nil }
                if id == wanted { return Data(bytes[position..<(position + length)]) }
                position += length
            }
            return nil
        }
        return value(of: 0x100E, in: payload).flatMap { value(of: 0x1045, in: $0) }.flatMap { String(data: $0, encoding: .utf8) }
    }

    /// Only NULL, Lock Control and Memory Control TLVs can be carried forward.
    private static func leadingTLVs(_ memory: Data) throws -> (length: Int, reservations: [Range<Int>]) {
        let start = memory.startIndex
        var index = start
        var controlsEnd = start
        var reservations: [Range<Int>] = []
        while index < memory.endIndex {
            let type = memory[index]
            switch type {
            case 0: index += 1
            case 1, 2:
                guard memory.endIndex - index >= 5, memory[index + 1] == 3 else { throw PM5FeatureError.invalidLength }
                let position = memory[index + 2]
                let size = Int(memory[index + 3])
                let format = memory[index + 4]
                let bytesPerPage = 1 << Int(format & 0x0F)
                let offset = Int(position & 0x0F)
                let address = Int(position >> 4) * bytesPerPage + offset
                // Size 0 means 256 units: bits for Lock Control, bytes for Memory Control.
                let units = size == 0 ? 256 : size
                let byteCount = type == 1 ? (units + 7) / 8 : units
                let reservation = address..<(address + byteCount)
                // Control addresses are absolute. Memory Control's high format nibble is RFU.
                guard offset < bytesPerPage, address >= 16, type == 1 || format >> 4 == 0,
                      !reservations.contains(where: { $0.overlaps(reservation) }) else {
                    throw PM5FeatureError.invalidResponse("Invalid NFC Type 2 control layout")
                }
                reservations.append(reservation)
                index += 5
                controlsEnd = index
            case 3, 0xFE: return (index - start, reservations)
            default: throw PM5FeatureError.invalidResponse("Unsupported data before the NDEF message")
            }
        }
        // Without an explicit NDEF or Terminator TLV, only NULL padding followed the last control.
        return (controlsEnd - start, reservations)
    }

    public static func encodeType2(message: Data, existingUserMemory: Data, capacity: Int) throws -> Data {
        let (prefix, reservations) = try leadingTLVs(existingUserMemory)
        guard !message.isEmpty, message.count <= 0xFFFF else { throw PM5FeatureError.invalidLength }
        let suffix = message.count + (message.count < 255 ? 3 : 5)
        guard capacity >= suffix, prefix <= capacity - suffix else { throw PM5FeatureError.invalidLength }
        // The writer starts at physical page 4 and writes whole four-byte pages,
        // even when the Terminator TLV does not use every byte of the last page.
        let lastWritePage = 4 + (prefix + suffix - 1) / 4
        guard !reservations.contains(where: { $0.lowerBound / 4 <= lastWritePage }) else {
            throw PM5FeatureError.memoryAccessDenied
        }
        var result = Data(existingUserMemory.prefix(prefix))
        result.append(3)
        if message.count < 255 {
            result.append(UInt8(message.count))
        } else {
            result.append(contentsOf: [0xFF, UInt8(message.count >> 8), UInt8(truncatingIfNeeded: message.count)])
        }
        result.append(message)
        result.append(0xFE)
        return result
    }

    public static func type2LengthOffsets(in userMemory: Data) -> [Int] {
        guard let leading = try? leadingTLVs(userMemory) else { return [] }
        let start = leading.length
        guard start + 1 < userMemory.count, userMemory[userMemory.startIndex + start] == 3 else { return [] }
        if userMemory[userMemory.startIndex + start + 1] != 0xFF { return [start + 1] }
        return start + 3 < userMemory.count ? [start + 2, start + 3] : []
    }
}
