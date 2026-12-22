import Foundation

/// NXP NTAG213/215/216 Rev. 3.2, figures 5–12 and tables 4, 8 and 28.
public enum PM5NTAGModel: UInt8, Equatable, Sendable, CaseIterable {
    case ntag213 = 0x0F, ntag215 = 0x11, ntag216 = 0x13

    public init?(version: Data) {
        guard version.count == 8, let model = Self(rawValue: version[version.startIndex + 6]),
              version == model.version else { return nil }
        self = model
    }

    public var version: Data { Data([0, 4, 4, 2, 1, 0, rawValue, 3]) }

    public var totalPages: Int {
        switch self {
        case .ntag213: return 45
        case .ntag215: return 135
        case .ntag216: return 231
        }
    }
    public var dynamicLockPage: Int { totalPages - 5 }
    /// Every lock and block-lock bit. The reserved bits must stay zero (figures 10–12).
    var dynamicLockBits: Data {
        switch self {
        case .ntag213: return Data([0xFF, 0x0F, 0x3F])
        case .ntag215: return Data([0xFF, 0x00, 0x0F])
        case .ntag216: return Data([0xFF, 0x3F, 0x7F])
        }
    }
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

/// A Type 2 chip named by its version reply. Naming more chips than PM5NTAGModel doesn't make them writable here.
struct PM5Type2Chip: Equatable, Sendable {
    struct Layout: Equatable, Sendable {
        let userPages: ClosedRange<Int>
        /// Nil when the two static lock bytes cover every user page.
        let dynamicLockPage: Int?
        let pagesPerLockBit: Int
        /// Holds AUTH0, the first page that needs a password, in its last byte.
        let configPage: Int

        static let small = Self(userPages: 4...15, dynamicLockPage: nil, pagesPerLockBit: 2, configPage: 16)
        static let medium = Self(userPages: 4...35, dynamicLockPage: 36, pagesPerLockBit: 2, configPage: 37)
        static func ntag(_ model: PM5NTAGModel) -> Self {
            Self(userPages: model.userPages, dynamicLockPage: model.dynamicLockPage,
                 pagesPerLockBit: model.pagesPerDynamicLockBit, configPage: model.dynamicLockPage + 1)
        }
    }

    let name: String
    let layout: Layout?
    /// NXP signs these chips with a key PM5NXPSignature knows.
    let isSigned: Bool

    /// Version bytes and names from the pinned client, cmdhfmfu.c:2687-2722.
    private static let known: [String: Self] = [
        "0004030101000B": Self(name: "MIFARE Ultralight EV1 (48 bytes)", layout: .small, isSigned: true),
        "0004030201000B": Self(name: "MIFARE Ultralight EV1 (48 bytes)", layout: .small, isSigned: true),
        "0004030101000E": Self(name: "MIFARE Ultralight EV1 (128 bytes)", layout: .medium, isSigned: true),
        "0004030201000E": Self(name: "MIFARE Ultralight EV1 (128 bytes)", layout: .medium, isSigned: true),
        "0004030102000B": Self(name: "MIFARE Ultralight Nano"),
        "0004030104000F": Self(name: "MIFARE Ultralight AES"),
        "0004030204000F": Self(name: "MIFARE Ultralight AES"),
        "0004030304000F": Self(name: "MIFARE Ultralight AES"),
        "0034210101000E": Self(name: "Ultralight EV1 compatible, by Mikron", layout: .medium),
        "0004040101000B": Self(name: "NTAG210", layout: .small),
        "0004040102000B": Self(name: "NTAG210 Micro"),
        "0004040202000B": Self(name: "NTAG210 Micro"),
        "0004040101000E": Self(name: "NTAG212", layout: .medium),
        "0004040201000F": Self(name: "NTAG213", layout: .ntag(.ntag213), isSigned: true),
        "0053040201000F": Self(name: "NTAG213 compatible, by Feiju", layout: .ntag(.ntag213)),
        "0004040201010F": Self(name: "NTAG213C"),
        "00040402010011": Self(name: "NTAG215", layout: .ntag(.ntag215), isSigned: true),
        "00053402010011": Self(name: "NTAG215 compatible, by Feiju", layout: .ntag(.ntag215)),
        "00040402010013": Self(name: "NTAG216", layout: .ntag(.ntag216), isSigned: true),
        "0004040401000F": Self(name: "NTAG213F", layout: .ntag(.ntag213)),
        "00040404010013": Self(name: "NTAG216F", layout: .ntag(.ntag216)),
        "0004040203000F": Self(name: "NTAG213 TagTamper"),
        "0004040204000F": Self(name: "NTAG223 DNA"),
        "0004040804000F": Self(name: "NTAG223 DNA StatusDetect"),
        "00040402050010": Self(name: "NTAG224 DNA"),
        "00040408050010": Self(name: "NTAG224 DNA StatusDetect"),
        "00040405020113": Self(name: "NTAG I²C 1K"),
        "00040405020115": Self(name: "NTAG I²C 2K"),
        "00040405020213": Self(name: "NTAG I²C plus 1K"),
        "00040405020215": Self(name: "NTAG I²C plus 2K")
    ]

    init(name: String, layout: Layout? = nil, isSigned: Bool = false) {
        self.name = name
        self.layout = layout
        self.isSigned = isSigned
    }

    init?(version: Data) {
        guard version.count == 8 else { return nil }
        let bytes = Array(version)
        if let chip = Self.known[PM5Hex.encode(bytes.prefix(7))] { self = chip; return }
        guard bytes[1] == 4, bytes[2] == 3 || bytes[2] == 4 else { return nil }
        self.init(name: bytes[2] == 4 ? "NTAG, unknown model" : "MIFARE Ultralight, unknown model")
    }
}
