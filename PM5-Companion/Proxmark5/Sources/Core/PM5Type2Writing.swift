import Foundation

/// Saved NFC Type 2 memory that can go back on a tag: a whole tag, or the one page an earlier write replaced.
public enum PM5Type2Saved: Equatable, Sendable {
    /// Pages 0–3 followed by the user memory.
    case memory(Data)
    case page(Int, Data)

    /// Nil for anything these apps can't write, such as a card of another kind.
    public init?(family: String, bytes: Data, notes: String) {
        guard ["NFC Type 2", "Type 2 pre-write backup"].contains(family) else { return nil }
        let bytes = Data(bytes)
        if bytes.count == 4 {
            guard let match = notes.firstMatch(of: #/^Original page (\d{1,3}),/#), let page = Int(match.1),
                  (4...225).contains(page) else { return nil }
            self = .page(page, bytes)
        } else {
            guard let geometry = try? PM5Type2Memory(first16: bytes.prefix(16)), bytes.count >= 16 + geometry.userBytes else { return nil }
            self = .memory(bytes.prefix(16 + geometry.userBytes))
        }
    }

    /// Whether this was read from the tag with this UID, as opposed to being copied to another one.
    public static func isSameTag(_ savedUID: String, _ uid: String) -> Bool { savedUID.uppercased() == uid.uppercased() }
}

extension PM5TagIO {
    /// Puts a saved copy on the selected tag. Its UID can't change. The tag's own memory is backed up first.
    /// A tag of another size gets only the message, because the lock bytes sit elsewhere.
    public func restore(_ saved: PM5Type2Saved, to tag: ISO14443ATag, backup: Backup) async throws -> WriteResult {
        let copy: Data
        switch saved {
        case .page(let page, let data): return try await writeType2Page(page, data: data, tag: tag, backup: backup)
        case .memory(let bytes): copy = Data(bytes.dropFirst(16))
        }
        let memory = try await readType2(tag).bytes
        let geometry = try PM5Type2Memory(first16: memory.prefix(16))
        let current = Data(memory.dropFirst(16))
        let target = copy.count == geometry.userBytes ? copy : try Self.message(in: copy, fitting: current)
        guard target != current else { return .unchanged }
        try await validateType2Writes(4...(3 + target.count / 4), geometry: geometry)
        try await backup(Capture(name: "Backup-Type2-\(tag.uid)-restore", family: "Type 2 pre-write backup",
                                 uid: tag.uid, bytes: memory, notes: "Full memory before restoring a saved copy"))
        try await writeUserMemory(target, over: memory)
        return .written
    }

    /// The copy's message laid out for a tag with this memory, and zeros after it so nothing old stays behind.
    private static func message(in copy: Data, fitting current: Data) throws -> Data {
        guard let message = try PM5NDEF.type2Message(copy), !message.isEmpty else {
            throw PM5FeatureError.invalidResponse("This copy comes from a tag of another size and has no link or text to carry over.")
        }
        do {
            let target = try PM5NDEF.encodeType2(message: message, existingUserMemory: current, capacity: current.count)
            return target + Data(count: current.count - target.count)
        } catch PM5FeatureError.invalidLength {
            throw PM5FeatureError.invalidResponse("The saved content doesn’t fit on this tag. Use a larger one.")
        }
    }

    // MARK: - Permanent lock

    /// Makes the selected NTAG213, 215 or 216 read-only. Nobody can undo this, the owner included.
    /// Safe to repeat after an interruption, because lock bits only add up.
    public func lockForGood(_ tag: ISO14443ATag) async throws -> WriteResult {
        let first = try await exchange(Data([0x30, 0]), label: "Check Type 2 CC").type2ReadData()
        let geometry = try PM5Type2Memory(first16: first)
        let (model, settings) = try await readLockSettings(geometry)
        // A password that covers the lock bytes would let only some of the writes through.
        guard Int(settings[7]) > model.dynamicLockPage else {
            throw PM5FeatureError.invalidResponse("This tag is protected by a password, so it can’t be locked here.")
        }
        guard !Self.isLockedForGood(first16: first, settings: settings, model: model) else { return .unchanged }

        // The read-only mark comes first: the static lock bits also freeze the page that holds it.
        var steps: [(page: Int, data: Data)] = []
        if first[10] & 0x08 == 0 { steps.append((3, first[12..<15] + [first[15] | 0x0F])) }
        steps.append((model.dynamicLockPage, model.dynamicLockBits + [0]))
        steps.append((2, first[8..<10] + [0xFF, 0xFF]))
        do {
            for (page, data) in steps {
                let reply = try await request(PM5TypeA.reader, PM5TypeA.writeLockPage(page, data: data, model: model), "Lock page \(page)", 12)
                guard try PM5TypeAResponse(reply: reply).type2WriteAccepted() else {
                    throw PM5FeatureError.invalidResponse("The tag refused a lock setting.")
                }
            }
            // New locks count only after the tag is selected again.
            try await reselect(tag)
            let locked = try await exchange(Data([0x30, 0]), label: "Verify lock").type2ReadData()
            let settingsAfter = try await exchange(Data([0x30, UInt8(model.dynamicLockPage)]), label: "Verify lock").type2ReadData()
            guard Self.isLockedForGood(first16: locked, settings: settingsAfter, model: model) else {
                throw PM5FeatureError.invalidResponse("The tag didn’t keep every lock setting.")
            }
        } catch {
            throw PM5FeatureError.invalidResponse("The lock didn’t finish, so the tag may be partly locked. "
                + "Locking it again is safe and completes it. \(error.localizedDescription)")
        }
        return .written
    }

    private static func isLockedForGood(first16: Data, settings: Data, model: PM5NTAGModel) -> Bool {
        first16[10] == 0xFF && first16[11] == 0xFF
            && zip(settings, model.dynamicLockBits).allSatisfy { $0 & $1 == $1 }
    }
}
