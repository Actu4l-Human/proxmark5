import Foundation

/// What a tag reveals about itself without a key.
public struct PM5TagDetails: Equatable, Sendable {
    public enum Writing: Equatable, Sendable {
        case open, partlyLocked, locked
        /// The first page that needs the password. Nil when the tag hides its settings too.
        case password(fromPage: Int?)
    }

    public struct Fact: Equatable, Identifiable, Sendable {
        public let title: String
        public let value: String
        public var id: String { title }
    }

    public let model: String
    public let memoryBytes: Int?
    /// Nil when this chip doesn't say, or these apps don't know its layout.
    public let writing: Writing?
    /// Whether NXP's factory signature fits this UID. Nil when the chip has none to check.
    public let hasValidSignature: Bool?

    init(model: String, memoryBytes: Int? = nil, writing: Writing? = nil, hasValidSignature: Bool? = nil) {
        self.model = model
        self.memoryBytes = memoryBytes
        self.writing = writing
        self.hasValidSignature = hasValidSignature
    }

    public var facts: [Fact] {
        var facts = [Fact(title: "Model", value: model)]
        if let memoryBytes { facts.append(Fact(title: "Memory", value: "\(memoryBytes.formatted()) bytes")) }
        if let writing {
            let value: String
            switch writing {
            case .open: value = "Can be written"
            case .partlyLocked: value = "Partly locked for good"
            case .locked: value = "Locked for good"
            case .password(let page): value = "Needs a password" + (page.map { " from page \($0)" } ?? "")
            }
            facts.append(Fact(title: "Writing", value: value))
        }
        if let hasValidSignature {
            facts.append(Fact(title: "Genuine NXP chip", value: hasValidSignature
                ? "Yes, the factory signature matches this UID" : "Not confirmed. The signature doesn’t match, so it may be a copy."))
        }
        return facts
    }
}

extension PM5TagIO {
    /// Reads what the tag reveals. Nil when there is nothing to add to its UID.
    public func details(of tag: ISO14443ATag) async throws -> PM5TagDetails? {
        guard let sak = UInt8(tag.sak, radix: 16) else { return nil }
        if sak == 0 { return try await type2Details(tag) }
        switch PM5MifareClassic.Size(sak: sak) {
        case .mini: return PM5TagDetails(model: "MIFARE Classic Mini", memoryBytes: 320)
        case .oneK: return PM5TagDetails(model: "MIFARE Classic 1K", memoryBytes: 1_024)
        case .fourK: return PM5TagDetails(model: "MIFARE Classic 4K", memoryBytes: 4_096)
        case nil: return sak & 0x20 != 0 ? try await smartCardDetails(tag) : nil
        }
    }

    public func details(of tag: PM5TypeVTag) async throws -> PM5TagDetails? {
        let maker = PM5InventoryKey(family: .nfcV, uid: tag.uid).flatMap { PM5TagRecognition.manufacturerHint(for: $0) }
        let reply = try await request(PM5Command.hf15Command, PM5TypeV.getSystemInfo(uidLSB: tag.uidOnWire),
                                      "ISO15693 memory geometry", 12)
        let info = try? PM5TypeVSystemInfo(reply: reply)
        guard maker != nil || info != nil else { return nil }
        return PM5TagDetails(model: "ISO 15693 tag" + (maker.map { ", probably by \($0)" } ?? ""),
                             memoryBytes: info.map { $0.blocks * $0.bytesPerBlock })
    }

    // MARK: - NFC Type 2

    private func type2Details(_ tag: ISO14443ATag) async throws -> PM5TagDetails {
        try await reselect(tag)
        let version = try await answer(Data([0x60]), label: "Read tag version").flatMap { try? $0.type2Version() }
        // A chip that refuses a command stays silent until it is selected again.
        if version == nil { try await reselect(tag) }
        let chip = version.flatMap(PM5Type2Chip.init)
        let first = try await answer(Data([0x30, 0]), label: "Read pages 0–3").flatMap { try? $0.type2ReadData() }

        var writing: PM5TagDetails.Writing?
        if let first, let layout = chip?.layout {
            let page = UInt8(layout.dynamicLockPage ?? layout.configPage)
            let settings = try await answer(Data([0x30, page]), label: "Read lock and password settings").flatMap { try? $0.type2ReadData() }
            if settings == nil { try await reselect(tag) }
            writing = Self.writing(first16: first, settings: settings, layout: layout)
        }
        var isSigned: Bool?
        if chip?.isSigned == true, let uid = try? PM5Hex.decode(tag.uid),
           let signature = try await answer(Data([0x3C, 0]), label: "Read chip signature").flatMap({ try? $0.type2Signature() }) {
            isSigned = PM5NXPSignature.isValid(signature, uid: uid)
        }
        return PM5TagDetails(model: chip?.name ?? "NFC Type 2, model not reported",
                             memoryBytes: first.flatMap { try? PM5Type2Memory(first16: $0) }?.userBytes ?? chip?.layout.map { $0.userPages.count * 4 },
                             writing: writing, hasValidSignature: isSigned)
    }

    /// settings: the 16 bytes read at the dynamic lock page, or at the configuration page of a chip without one.
    static func writing(first16: Data, settings: Data?, layout: PM5Type2Chip.Layout) -> PM5TagDetails.Writing {
        // The read-only mark in the capability container can't be cleared either, and phones obey it.
        let isReadOnly = first16[12] == 0xE1 && first16[15] & 0x0F == 0x0F
        guard let settings else { return isReadOnly ? .locked : .password(fromPage: nil) }
        let staticLocks = UInt16(first16[10]) | UInt16(first16[11]) << 8
        let locked = layout.userPages.filter { page in
            if page < 16 { return staticLocks & (1 << page) != 0 }
            let bit = (page - 16) / layout.pagesPerLockBit
            return settings[bit / 8] & (1 << (bit % 8)) != 0
        }
        if locked.count == layout.userPages.count { return .locked }
        let firstProtectedPage = Int(settings[layout.dynamicLockPage == nil ? 3 : 7])
        if firstProtectedPage <= layout.userPages.upperBound { return .password(fromPage: firstProtectedPage) }
        // The mark is written first, so a lock that was cut off after it leaves a read-only tag with open lock bits.
        return locked.isEmpty && !isReadOnly ? .open : .partlyLocked
    }

    /// Wakes the same tag again and leaves the antenna on.
    func reselect(_ tag: ISO14443ATag) async throws {
        guard try await selectType2().uid == tag.uid else {
            throw PM5FeatureError.invalidResponse("A different tag is on the PM5 now. Find the tag again.")
        }
    }

    // MARK: - Smart cards

    private func smartCardDetails(_ tag: ISO14443ATag) async throws -> PM5TagDetails {
        let generic = PM5TagDetails(model: "Smart card, such as a bank card, an ID or a phone")
        let select = try PM5TypeA.command(flags: PM5TypeA.connect | PM5TypeA.clearTrace | PM5TypeA.keepField)
        guard let card = try PM5TagRecognition.parseTypeA(await request(PM5TypeA.reader, select, "Select smart card", 12)),
              // A UID starting with 08 is random and changes with every selection.
              card.uid == tag.uid || (card.uid.count == 8 && card.uid.hasPrefix("08")), !card.ats.isEmpty else { return generic }
        // DESFire GetVersion in ISO framing. Other cards refuse it without changing anything.
        let reply = try await answer(Data([0x02, 0x90, 0x60, 0, 0, 0]), label: "Read card version")
        guard let bytes = reply.map({ Array($0.bytes) }), bytes.count == 12, PM5Wire.crcA(bytes) == 0,
              bytes[0] == 0x02, bytes[1] == 0x04, bytes[8] == 0x91, bytes[9] == 0xAF,
              let name = Self.nxpCardName(type: bytes[2], major: bytes[4], minor: bytes[5]) else { return generic }
        // An even size byte is an exact power of two, an odd one only a range.
        let size = bytes[6]
        return PM5TagDetails(model: name, memoryBytes: size.isMultiple(of: 2) && (16...32).contains(size) ? 1 << (Int(size) / 2) : nil)
    }

    /// The pinned client's table, cmdhfmfdes.c:331-388.
    static func nxpCardName(type: UInt8, major: UInt8, minor: UInt8) -> String? {
        switch (type, major, minor) {
        case (0x01, 0x00, 0x02): return "MIFARE DESFire (MF3ICD40)"
        case (0x01, 0x01, 0x00): return "MIFARE DESFire EV1"
        case (0x01, 0x12, 0x00), (0x01, 0x22, 0x00), (0x81, 0x42, 0x00), (0x91, 0x62, 0x00), (0x91, 0x62, 0x01): return "MIFARE DESFire EV2"
        case (0x01, 0x33, 0x00), (0x81, 0x43, 0x01): return "MIFARE DESFire EV3"
        case (0x08, 0x30, 0x00): return "MIFARE DESFire Light"
        case (0x01, 0xA0, 0x00): return "MIFARE DUOX"
        case (0x02, 0x11, 0x00): return "MIFARE Plus EV1"
        case (0x02, 0x22, 0x00): return "MIFARE Plus EV2"
        case (0x04, 0x30, 0x00): return "NTAG 424 DNA"
        case (_, 0x10, 0x00): return "NTAG 413 DNA"
        default: return nil
        }
    }

    /// Nil when the tag refuses the command or stays silent. A lost connection still throws.
    private func answer(_ command: Data, label: String) async throws -> PM5TypeAResponse? {
        let reply = try await request(PM5TypeA.reader, PM5TypeA.exchange(command), label, 12)
        return try? PM5TypeAResponse(reply: reply)
    }
}
