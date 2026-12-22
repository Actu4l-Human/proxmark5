import Foundation

/// NXP NTAG213/215/216 Rev. 3.2, figures 5–12 and tables 4, 8 and 28.
public enum PM5NTAGModel: UInt8, Equatable, Sendable, CaseIterable {
    case ntag213 = 0x0F, ntag215 = 0x11, ntag216 = 0x13

    public init?(version: Data) {
        guard version.count == 8, let model = Self(rawValue: version[version.startIndex + 6]),
              version == model.version else { return nil }
        self = model
    }

    var version: Data { Data([0, 4, 4, 2, 1, 0, rawValue, 3]) }

    public var totalPages: Int {
        switch self {
        case .ntag213: return 45
        case .ntag215: return 135
        case .ntag216: return 231
        }
    }
    public var dynamicLockPage: Int { totalPages - 5 }
    public var userPages: ClosedRange<Int> { 4...(dynamicLockPage - 1) }
    public var pagesPerDynamicLockBit: Int { self == .ntag213 ? 2 : 16 }
    public var capacityByte: UInt8 {
        switch self {
        case .ntag213: return 0x12
        case .ntag215: return 0x3E
        case .ntag216: return 0x6D
        }
    }
}
