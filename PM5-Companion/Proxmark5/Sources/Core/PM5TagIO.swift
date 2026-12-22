import Foundation

/// Tag reads and verified writes shared by the iPhone and Mac apps. The caller owns the
/// connection and the RF field, and stores the backup it is handed before a write starts.
@MainActor
public struct PM5TagIO {
    public typealias Request = (_ command: UInt16, _ payload: Data, _ label: String,
                                _ timeout: TimeInterval) async throws -> PM5Reply
    public typealias Backup = (Capture) async throws -> Void

    /// Tag memory, named and described the way both apps store and export it.
    public struct Capture: Equatable, Sendable {
        public let name: String
        public let family: String
        public let uid: String
        public let bytes: Data
        public let notes: String
        /// MIFARE Classic sectors the key did not open. Their bytes are zero, not card data.
        public let unreadSectors: [Int]?

        init(name: String, family: String, uid: String, bytes: Data, notes: String, unreadSectors: [Int]? = nil) {
            self.name = name
            self.family = family
            self.uid = uid
            self.bytes = bytes
            self.notes = notes
            self.unreadSectors = unreadSectors
        }
    }

    public enum WriteResult { case written, unchanged }

    let request: Request
    let progress: (String) -> Void

    public init(request: @escaping Request, progress: @escaping (String) -> Void) {
        self.request = request
        self.progress = progress
    }

    // MARK: - ISO 14443-A

    public func probeA() async throws -> ISO14443ATag? {
        let reply = try await request(PM5TypeA.reader, PM5TypeA.select(), "Select HF-A tag", 12)
        try reply.requireSuccess("HF-A selection")
        return try PM5TagRecognition.parseTypeA(reply)
    }

    /// Leaves the field on for the exchanges that follow.
    public func selectType2() async throws -> ISO14443ATag {
        let reply = try await request(PM5TypeA.reader, PM5TypeA.select(keep: true), "Select Type 2 tag", 12)
        try reply.requireSuccess("Type 2 selection")
        guard let tag = ISO14443ATag(response: reply) else {
            throw PM5FeatureError.invalidResponse("No Type 2-compatible ISO14443-A tag")
        }
        guard tag.sak == "00" else {
            throw PM5FeatureError.invalidResponse("Selected tag is not a supported NFC Type 2 memory tag (SAK must be 00).")
        }
        return tag
    }

    /// The tag must already be selected with `selectType2`.
    public func readType2(_ tag: ISO14443ATag) async throws -> Capture {
        let first = try await exchange(Data([0x30, 0]), label: "Read pages 0–3").type2ReadData()
        let geometry = try PM5Type2Memory(first16: first)
        var memory = first
        for page in stride(from: 4, to: geometry.pages, by: 4) {
            try Task.checkCancellation()
            let block = try await exchange(Data([0x30, UInt8(page)]), label: "Read pages \(page)–\(page + 3)").type2ReadData()
            memory.append(block.prefix(min(16, (geometry.pages - page) * 4)))
            progress("Type 2 · page \(min(page + 4, geometry.pages))/\(geometry.pages)")
        }
        return Capture(name: "Type2-\(tag.uid)", family: "NFC Type 2", uid: tag.uid, bytes: memory,
                       notes: "\(geometry.pages) pages · \(geometry.userBytes) user bytes")
    }

    /// Reads, backs up, writes and verifies. Returns the number of user pages the message covers.
    public func writeNDEF(_ content: PM5NDEFContent, to tag: ISO14443ATag, backup: Backup) async throws -> Int {
        let memory = try await readType2(tag).bytes
        let geometry = try PM5Type2Memory(first16: memory.prefix(16))
        let message = try PM5NDEF.encodeMessage(content)
        var target = try PM5NDEF.encodeType2(message: message, existingUserMemory: memory.dropFirst(16),
                                             capacity: geometry.userBytes)
        while !target.count.isMultiple(of: 4) { target.append(0) }
        let pages = 4...(3 + target.count / 4)
        try await validateType2Writes(pages, geometry: geometry)
        try await backup(Capture(name: "Backup-Type2-\(tag.uid)-ndef", family: "Type 2 pre-write backup",
                                 uid: tag.uid, bytes: memory, notes: "Full memory before NDEF write"))
        try await writeUserMemory(target, over: memory)
        return pages.count
    }

    /// Writes whole pages from page 4 and reads them back. `memory` is the tag's current content from page 0.
    func writeUserMemory(_ target: Data, over memory: Data) async throws {
        let pages = 4...(3 + target.count / 4)
        var offsets = PM5NDEF.type2LengthOffsets(in: target)
        // The FF discriminator can be on the page before the extended
        // length. Publish it last so an interruption leaves length zero.
        if offsets.count == 2 { offsets.insert(offsets[0] - 1, at: 0) }
        let lengthPages = Set(offsets.map { 4 + $0 / 4 }).sorted()

        func pageData(_ page: Int) -> Data {
            let start = (page - 4) * 4
            return target.subdata(in: start..<(start + 4))
        }
        // Invalidate the message length first, then publish it only after all data pages ACK.
        for page in lengthPages {
            var bytes = pageData(page)
            for offset in offsets where 4 + offset / 4 == page { bytes[offset % 4] = 0 }
            try await sendType2Page(page, data: bytes)
        }
        for page in pages where !lengthPages.contains(page) {
            try Task.checkCancellation()
            let bytes = pageData(page)
            if memory[(page * 4)..<(page * 4 + 4)] != bytes {
                try await sendType2Page(page, data: bytes)
            }
            progress("Type 2 · writing page \(page)/\(pages.upperBound)")
        }
        for page in lengthPages.reversed() { try await sendType2Page(page, data: pageData(page)) }
        for offset in stride(from: 0, to: target.count, by: 16) {
            try Task.checkCancellation()
            let page = UInt8(4 + offset / 4)
            let bytes = try await exchange(Data([0x30, page]), label: "Verify NDEF").type2ReadData()
            let end = min(offset + 16, target.count)
            guard bytes.prefix(end - offset) == target[offset..<end] else {
                throw PM5FeatureError.invalidResponse("The tag didn’t keep what was written. Its original memory was saved as a backup first.")
            }
        }
    }

    /// The tag must already be selected with `selectType2`.
    public func writeType2Page(_ page: Int, data: Data, tag: ISO14443ATag, backup: Backup) async throws -> WriteResult {
        let first = try await exchange(Data([0x30, 0]), label: "Check Type 2 CC").type2ReadData()
        let geometry = try PM5Type2Memory(first16: first)
        try await validateType2Writes(page...page, geometry: geometry)
        let previousPages = try await exchange(Data([0x30, UInt8(page)]), label: "Back up user page \(page)").type2ReadData()
        let original = Data(previousPages.prefix(4))
        try await backup(Capture(name: "Backup-Type2-\(tag.uid)-page-\(page)", family: "Type 2 pre-write backup",
                                 uid: tag.uid, bytes: original, notes: "Original page \(page), prior to attempted write"))
        guard original != data else { return .unchanged }
        try await sendType2Page(page, data: data)
        let readback = try await exchange(Data([0x30, UInt8(page)]), label: "Verify Type 2 write").type2ReadData()
        guard Data(readback.prefix(4)) == data else { throw PM5FeatureError.invalidResponse("Write verification mismatch") }
        return .written
    }

    func exchange(_ data: Data, label: String) async throws -> PM5TypeAResponse {
        try PM5TypeAResponse(reply: await request(PM5TypeA.reader, PM5TypeA.exchange(data), label, 12))
    }

    /// Only the three NTAG models these apps write to pass. The bytes start at the model's dynamic lock page.
    func readLockSettings(_ geometry: PM5Type2Memory) async throws -> (model: PM5NTAGModel, settings: Data) {
        let reply = try await request(PM5TypeA.reader, PM5TypeA.getVersion(), "Read tag version", 12)
        let version = try PM5TypeAResponse(reply: reply).type2Version()
        guard let model = PM5NTAGModel(version: version), geometry.userBytes == Int(model.capacityByte) * 8 else {
            throw PM5FeatureError.memoryAccessDenied
        }
        return (model, try await exchange(Data([0x30, UInt8(model.dynamicLockPage)]),
                                          label: "Read lock and configuration pages").type2ReadData())
    }

    func validateType2Writes(_ pages: ClosedRange<Int>, geometry: PM5Type2Memory) async throws {
        var model: PM5NTAGModel?
        var lockAndConfig: Data?
        // Multi-page writes must not invalidate a length before discovering
        // that a later page, even a low one, is password protected.
        if pages.upperBound > 15 || pages.lowerBound != pages.upperBound {
            (model, lockAndConfig) = try await readLockSettings(geometry)
        }
        for page in pages {
            try geometry.validateWrite(page: page, model: model, lockAndConfig: lockAndConfig)
        }
    }

    private func sendType2Page(_ page: Int, data: Data) async throws {
        try Task.checkCancellation()
        let write = try PM5TypeA.writeUserPage(UInt8(page), data: data)
        let reply = try await request(PM5TypeA.reader, write, "Write user page \(page)", 12)
        guard try PM5TypeAResponse(reply: reply).type2WriteAccepted() else {
            throw PM5FeatureError.invalidResponse("Tag rejected write")
        }
    }

    // MARK: - MIFARE Classic

    /// Reads with one known key. Sectors it does not open stay zero and are listed in the capture.
    public func readClassic(_ tag: ISO14443ATag, size: PM5MifareClassic.Size, key: Data,
                            keyType: PM5MifareClassic.KeyType) async throws -> Capture {
        var memory = Data(count: size.totalBytes)
        var unread: [Int] = []
        for sector in 0..<size.sectorCount {
            try Task.checkCancellation()
            progress("Classic · sector \(sector + 1)/\(size.sectorCount)")
            let payload = try PM5MifareClassic.readSectorPayload(sector: UInt8(sector), keyType: keyType, key: key)
            let reply = try await request(PM5MifareClassic.readSector, payload, "Read sector \(sector)", 5)
            // Each sector command selects independently and returns no UID.
            // Reselect even on a rejected sector: SELECT clears the private
            // exchange from the firmware trace and brackets the next read.
            guard try await probeA() == tag else {
                throw PM5FeatureError.invalidResponse("The card changed or was removed. No Classic capture was saved.")
            }
            guard let bytes = try PM5MifareClassic.sectorData(reply: reply, size: size, sector: sector) else {
                unread.append(sector)
                continue
            }
            // Copy data blocks and access conditions only. Neither trailer key belongs in a portable dump.
            let offset = size.byteRange(sector: sector).lowerBound
            let trailer = bytes.count - 16
            memory.replaceSubrange(offset..<(offset + trailer), with: bytes.prefix(trailer))
            let access = offset + trailer + 6
            memory.replaceSubrange(access..<(access + 4), with: bytes.suffix(10).prefix(4))
        }
        let read = size.sectorCount - unread.count
        guard read > 0 else { throw PM5FeatureError.invalidResponse("No sector could be read with the entered key") }
        let notes = "\(read)/\(size.sectorCount) sectors read"
            + (unread.isEmpty ? "" : " · unread sectors: " + unread.map(String.init).joined(separator: ", "))
            + " · trailer keys omitted · UID checked between reads; sector replies are not bound to a UID"
        return Capture(name: "Classic-\(tag.uid)", family: "MIFARE Classic", uid: tag.uid, bytes: memory, notes: notes,
                       unreadSectors: unread.isEmpty ? nil : unread)
    }

    // MARK: - ISO 15693

    public func probeV() async throws -> PM5TypeVTag? {
        let reply = try await request(PM5Command.hf15Command, PM5TypeV.inventory(), "ISO 15693 inventory", 12)
        // PM3_ETIMEOUT with no RF bytes is a single-slot miss, not a transport timeout.
        if reply.status == -4, reply.payload.isEmpty { return nil }
        try reply.requireSuccess("ISO 15693 inventory")
        return try PM5TypeVTag(reply: reply)
    }

    public func readTypeV(_ tag: PM5TypeVTag) async throws -> Capture {
        let info = try await systemInfo(tag)
        var memory = Data()
        for block in 0..<info.blocks {
            memory.append(try await readBlock(block, tag: tag, size: info.bytesPerBlock))
            progress("ISO15693 · block \(block + 1)/\(info.blocks)")
        }
        return Capture(name: "ISO15693-\(tag.uid)", family: "ISO 15693", uid: tag.uid, bytes: memory,
                       notes: "\(info.blocks) blocks × \(info.bytesPerBlock) bytes")
    }

    public func writeTypeVBlock(_ block: Int, data: Data, tag: PM5TypeVTag, backup: Backup) async throws -> WriteResult {
        let info = try await systemInfo(tag)
        guard block >= 0, block < info.blocks, data.count == info.bytesPerBlock else {
            throw PM5FeatureError.memoryAccessDenied
        }
        let original = try await readBlock(block, tag: tag, size: info.bytesPerBlock)
        try await backup(Capture(name: "Backup-ISO15693-\(tag.uid)-block-\(block)", family: "ISO 15693 pre-write backup",
                                 uid: tag.uid, bytes: original, notes: "Original block \(block), prior to attempted write"))
        guard original != data else { return .unchanged }
        let reply = try await request(PM5Command.hf15Command,
                                      PM5TypeV.writeBlock(UInt8(block), uidLSB: tag.uidOnWire, contents: data),
                                      "Write ISO15693 block \(block)", 12)
        guard try PM5TypeV.validatedRF(reply).count == 1 else {
            throw PM5FeatureError.invalidResponse("Unexpected ISO15693 write ACK")
        }
        guard try await readBlock(block, tag: tag, size: info.bytesPerBlock) == data else {
            throw PM5FeatureError.invalidResponse("ISO15693 write did not verify")
        }
        return .written
    }

    private func systemInfo(_ tag: PM5TypeVTag) async throws -> PM5TypeVSystemInfo {
        let reply = try await request(PM5Command.hf15Command, PM5TypeV.getSystemInfo(uidLSB: tag.uidOnWire),
                                      "ISO15693 memory geometry", 12)
        let result = try PM5TypeVSystemInfo(reply: reply)
        guard result.uidOnWire == tag.uidOnWire else {
            throw PM5FeatureError.invalidResponse("ISO15693 system-info UID does not match the selected tag.")
        }
        return result
    }

    private func readBlock(_ block: Int, tag: PM5TypeVTag, size: Int) async throws -> Data {
        let reply = try await request(PM5Command.hf15Command, PM5TypeV.readBlock(UInt8(block), uidLSB: tag.uidOnWire),
                                      "Read ISO15693 block \(block)", 12)
        let frame = try PM5TypeV.validatedRF(reply)
        guard frame.count == 1 + size else { throw PM5FeatureError.invalidResponse("Unexpected ISO15693 block size") }
        return Data(frame.dropFirst())
    }
}

extension PM5TagIO {
    /// Replaces emulator memory and verifies the entire image before it can be started.
    public func loadEmulator(_ image: PM5EmulatorImage.Image, emulatorBytes: Int) async throws {
        guard emulatorBytes == 0 || image.bytes.count <= emulatorBytes else {
            throw PM5FeatureError.invalidResponse("The image exceeds the PM5 emulator memory size.")
        }
        let chunks = PM5EmulatorImage.memsetPayloads(for: image)
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            progress("Writing emulator memory · \(index + 1)/\(chunks.count)")
            let reply = try await request(PM5EmulatorImage.memset, chunk, "Write emulator memory", 12)
            try reply.requireSuccess("Writing emulator memory")
            guard reply.payload.isEmpty else { throw PM5FeatureError.invalidResponse("Unexpected emulator write reply") }
        }
        for (index, chunk) in chunks.enumerated() {
            try Task.checkCancellation()
            progress("Verifying emulator memory · \(index + 1)/\(chunks.count)")
            // MEMGET uses the same block/count/width prefix as MEMSET, without flags.
            let reply = try await request(PM5EmulatorImage.memget, chunk.prefix(4), "Verify test image", 12)
            try reply.requireSuccess("Reading emulator memory")
            guard reply.payload.elementsEqual(chunk.dropFirst(5)) else {
                throw PM5FeatureError.invalidResponse("Emulator memory verification mismatch")
            }
        }
    }
}

extension PM5Reply {
    public func requireSuccess(_ context: String) throws {
        guard status == 0 else {
            throw PM5FeatureError.invalidResponse("\(context) failed (PM5 status \(status), reason \(reason))")
        }
    }
}
