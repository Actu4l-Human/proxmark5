import Foundation

public enum PM5TagRecognition {
    public enum ProtocolHint: Equatable, Sendable {
        case unclassified, type2Candidate, classicCandidate, isoDEPAdvertised, iso15693
    }

    /// The firmware normally includes a full selection struct even when there
    /// is no card. Older short no-selection replies are also accepted; neither
    /// path inspects bytes beyond the selection status as a UID.
    public static func parseTypeA(_ reply: PM5Reply) throws -> ISO14443ATag? {
        let failure = PM5FeatureError.invalidResponse("Malformed ISO 14443-A selection reply.")
        let payload = reply.payload
        guard reply.command == PM5TypeA.reader, reply.status == 0,
              payload.count >= 4, let size = PM5Wire.word16(payload, at: 0),
              size <= 271, payload.count == 4 + Int(size), payload[3] == 0 else { throw failure }
        let selection = payload[2]
        if selection == 0, size == 0 || size == 271 { return nil }
        // Status 3 is proprietary anticollision: the PM5 may detect a tag
        // without retrieving a UID. Do not report one from incomplete bytes.
        if selection == 3, size == 271 { return nil }
        guard selection == 1 || selection == 2, let tag = ISO14443ATag(response: reply) else { throw failure }
        return tag
    }

    static func protocolHint(for sample: PM5InventorySample) -> ProtocolHint {
        if sample.key.family == .nfcV { return .iso15693 }
        guard let sak = UInt8(sample.sak, radix: 16), sak & 0x04 == 0 else { return .unclassified }
        if PM5MifareClassic.Size(sak: sak) != nil { return .classicCandidate }
        if sak & 0x20 != 0 { return .isoDEPAdvertised }
        if sak == 0, sample.key.uid.count == 14, sample.atqa == "4400" {
            return .type2Candidate
        }
        return .unclassified
    }

    /// A UID prefix suggests the IC manufacturer assignment only. It neither
    /// proves a manufacturer nor identifies a particular product or owner.
    static func manufacturerHint(for key: PM5InventoryKey) -> String? {
        let prefix: Substring
        switch key.family {
        case .hfA:
            guard key.uid.count == 14 else { return nil }
            prefix = key.uid.prefix(2)
        case .nfcV:
            guard key.uid.hasPrefix("E0") else { return nil }
            prefix = key.uid.dropFirst(2).prefix(2)
        }
        switch prefix {
        case "02": return "STMicroelectronics"
        case "04": return "NXP Semiconductors"
        case "05": return "Infineon Technologies"
        case "07": return "Texas Instruments"
        default: return nil
        }
    }
}
