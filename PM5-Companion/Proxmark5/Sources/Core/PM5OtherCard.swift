import Foundation

/// A card these apps can name but not read.
public struct PM5OtherCard: Equatable, Sendable {
    public enum Family: CaseIterable, Sendable {
        case typeB, srx, felica, iclass

        public var command: UInt16 {
            switch self {
            case .typeB, .srx: return 0x0305
            case .felica: return 0x03A2
            case .iclass: return 0x0394
            }
        }

        public var name: String {
            switch self {
            case .typeB: return "ISO 14443-B"
            case .srx: return "ST25TB or SRx"
            case .felica: return "FeliCa"
            case .iclass: return "iCLASS or PicoPass"
            }
        }

        public var note: String {
            switch self {
            case .typeB: return "Used by some ID, bank and transit cards. Its ID may change each time it is read."
            case .srx: return "Used by some transit tickets and toys."
            case .felica: return "Used by transit and payment cards, mostly in Japan."
            case .iclass: return "Used by HID access cards."
            }
        }

        /// Each request selects once and switches the antenna off again.
        var payload: Data {
            switch self {
            // iso14b_raw_cmd_t: connect, disconnect, clear trace and one select type; no timeout or raw bytes.
            case .typeB: return Data(PM5Wire.le16(0x0843)) + Data(count: 6)
            case .srx: return Data(PM5Wire.le16(0x0883)) + Data(count: 6)
            // felica_raw_cmd_t: connect and clear trace; polls every system code.
            case .felica: return Data([0x81, 0, 0, 0, 0])
            // iclass_card_select_t: init and clear trace; page 0.
            case .iclass: return Data([0x03, 0])
            }
        }
    }

    public let family: Family
    public let id: String

    /// Nil when no card of this family answered. The firmware reports that as an error status.
    static func parse(_ reply: PM5Reply, family: Family) throws -> Self? {
        guard reply.command == family.command else { throw malformed }
        guard reply.status == 0 else { return nil }
        let payload = Data(reply.payload)
        let uid: Data
        switch family {
        case .typeB: // iso14b_card_select_t: uid[10], uidlen, atqb[7], chipid, cid
            guard payload.count == 20, payload[10] == 4 else { throw malformed }
            uid = payload.prefix(4)
        case .srx: // The client shows this UID in reverse, starting with ST's D0 02.
            guard payload.count == 20, payload[10] == 8 else { throw malformed }
            uid = Data(payload.prefix(8).reversed())
        case .felica: // felica_card_select_t starts with the IDm.
            guard payload.count == 34 else { throw malformed }
            uid = payload.prefix(8)
        case .iclass: // iclass_card_select_resp_t: status, then six 8-byte blocks starting with the CSN
            guard payload.count == 49 else { throw malformed }
            guard payload[0] & 1 != 0 else { return nil }
            uid = payload[1..<9]
        }
        guard uid.contains(where: { $0 != 0 }) else { throw malformed }
        return Self(family: family, id: PM5Hex.encode(uid))
    }

    private static var malformed: PM5FeatureError { .invalidResponse("The PM5 sent an unexpected card reply.") }
}

extension PM5TagIO {
    public func probe(_ family: PM5OtherCard.Family) async throws -> PM5OtherCard? {
        try PM5OtherCard.parse(await request(family.command, family.payload, "Look for \(family.name)", 12), family: family)
    }
}
