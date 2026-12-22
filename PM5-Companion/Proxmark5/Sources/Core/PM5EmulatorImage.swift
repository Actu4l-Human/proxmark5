import Foundation

public enum PM5EmulatorImage {
    public static let memset: UInt16 = 0x0602
    public static let memget: UInt16 = 0x0603
    public static let maximumBytes = 8192
    private static let prefixLength = 56

    public struct Image: Equatable, Sendable {
        public let bytes: Data
        public let tagType: UInt8
    }

    public static func type2(dump: Data) throws -> Image {
        let first = Data(dump.prefix(16))
        let geometry = try PM5Type2Memory(first16: first)
        // The firmware substitutes an NTAG215 identity for an empty version header.
        guard let model = PM5NTAGModel.allCases.first(where: { $0.capacityByte == first[14] }) else {
            throw PM5FeatureError.invalidResponse("Only NTAG213, NTAG215 and NTAG216 memory layouts can be loaded for emulation.")
        }
        // A Companion capture ends at the CC boundary. Some complete user-area
        // dumps include the extra 2/4 pages on a 215/216. Never import config.
        let userEnd = model.dynamicLockPage
        guard dump.count == geometry.pages * 4 || dump.count == userEnd * 4 else {
            throw PM5FeatureError.invalidLength
        }
        let pages = model.totalPages
        let length = prefixLength + pages * 4
        guard length <= maximumBytes, let lastPage = UInt8(exactly: pages - 1) else {
            throw PM5FeatureError.invalidLength
        }
        var bytes = Data(count: length)
        bytes[11] = lastPage
        for flagOffset in [47, 51, 55] { bytes[flagOffset] = 0xBD }
        bytes.replaceSubrange(0..<8, with: model.version)
        // Synthetic configuration: no locks, passwords or signature. AUTH0 disabled.
        bytes[prefixLength + userEnd * 4 + 7] = 0xFF
        // Keep the captured CC and user pages but give the lab image a new
        // identity. The two BCC bytes must agree with its anticollision UID.
        let base = prefixLength
        bytes[base] = 0x04
        for byteOffset in [1, 2, 4, 5, 6, 7] { bytes[base + byteOffset] = UInt8.random(in: .min ... .max) }
        bytes[base + 3] = 0x88 ^ bytes[base] ^ bytes[base + 1] ^ bytes[base + 2]
        bytes[base + 8] = bytes[base + 4] ^ bytes[base + 5] ^ bytes[base + 6] ^ bytes[base + 7]
        bytes.replaceSubrange((base + 9)..<(base + dump.count), with: dump.dropFirst(9))
        return Image(bytes: bytes, tagType: 7)
    }

    /// A new tag that holds only this record. Phones see it as read-only, so none offers to overwrite it.
    public static func type2(content: PM5NDEFContent) throws -> Image {
        guard let model = PM5NTAGModel.smallest(for: content) else {
            throw PM5FeatureError.invalidResponse("This is too long for a tag.")
        }
        let capacity = Int(model.capacityByte) * 8
        var dump = Data(count: 12) + Data([0xE1, 0x10, model.capacityByte, 0x0F])
        dump.append(try PM5NDEF.encodeType2(message: PM5NDEF.encodeMessage(content), existingUserMemory: Data(), capacity: capacity))
        dump.append(Data(count: 16 + capacity - dump.count))
        return try type2(dump: dump)
    }

    public static func memsetPayloads(for image: Image) -> [Data] {
        stride(from: 0, to: image.bytes.count, by: 512).map { offset in
            let end = min(offset + 512, image.bytes.count)
            var payload = memgetPayload(block: UInt16(offset / 4), count: UInt8((end - offset) / 4))
            payload.append(offset == 0 ? 1 : 0)
            payload.append(image.bytes[offset..<end])
            return payload
        }
    }

    public static func memgetPayload(block: UInt16, count: UInt8) -> Data {
        Data(PM5Wire.le16(block) + [count, 4])
    }
}
