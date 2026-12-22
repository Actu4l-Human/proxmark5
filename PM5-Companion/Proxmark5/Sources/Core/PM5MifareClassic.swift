import Foundation

public enum PM5MifareClassic {
    public static let readSector: UInt16 = 0x0621

    public enum Size: Equatable, Sendable {
        case mini, oneK, fourK

        public init?(sak: UInt8) {
            switch sak {
            case 0x09: self = .mini
            case 0x08: self = .oneK
            case 0x18: self = .fourK
            default: return nil
            }
        }

        public init?(byteCount: Int) {
            switch byteCount {
            case Self.mini.totalBytes: self = .mini
            case Self.oneK.totalBytes: self = .oneK
            case Self.fourK.totalBytes: self = .fourK
            default: return nil
            }
        }

        public var sectorCount: Int {
            switch self { case .mini: return 5; case .oneK: return 16; case .fourK: return 40 }
        }

        public func blockCount(sector: Int) -> Int { sector < 32 ? 4 : 16 }
        public func byteRange(sector: Int) -> Range<Int> {
            let start = sector < 32 ? sector * 64 : 2048 + (sector - 32) * 256
            return start..<(start + blockCount(sector: sector) * 16)
        }
        public var totalBytes: Int { self == .fourK ? 4096 : sectorCount * 64 }
    }

    public enum KeyType: UInt8, Sendable { case a = 0, b = 1 }

    public static func readSectorPayload(sector: UInt8, keyType: KeyType, key: Data) throws -> Data {
        guard key.count == 6, sector < 40 else { throw PM5FeatureError.invalidLength }
        return Data([sector, keyType.rawValue]) + key
    }

    public static func sectorData(reply: PM5Reply, size: Size, sector: Int) throws -> Data? {
        guard reply.command == readSector, (0..<size.sectorCount).contains(sector) else {
            throw PM5FeatureError.invalidResponse("Unexpected Classic sector reply")
        }
        guard reply.status == 0 else { return nil }
        guard reply.payload.count == 16 * size.blockCount(sector: sector) else {
            throw PM5FeatureError.invalidResponse("Incorrect Classic sector length")
        }
        return reply.payload
    }
}
