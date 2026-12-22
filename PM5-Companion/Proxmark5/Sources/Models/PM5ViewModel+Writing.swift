import Foundation

@MainActor
extension PM5ViewModel {
    struct Type2Target: Identifiable {
        let id = UUID()
        let uid: String
        let details: PM5TagDetails?
        fileprivate let connectionEpoch: UInt64
    }

    func checkType2Target(_ ready: @escaping (Type2Target) -> Void) {
        tagWriteNotice = nil
        let epoch = connectionEpoch
        var target: Type2Target?
        run("Checking the tag", requireRF: true, dropField: true, onFinish: {
            if self.canUseRF, self.connectionEpoch == epoch, let target { ready(target) }
        }, {
            let tag = try await self.selectType2()
            let details = try await self.tagIO.details(of: tag)
            target = Type2Target(uid: tag.uid, details: details, connectionEpoch: epoch)
        })
    }

    func writeType2NDEF(_ content: PM5NDEFContent, confirmedTarget: Type2Target) {
        run("Writing to the tag", requireRF: true, dropField: true) {
            self.tagWriteNotice = nil
            self.interruptedTagChangeWarning = nil
            let tag = try await self.reselectConfirmedType2(confirmedTarget)
            // Even a non-Wi-Fi write reads the original memory, which may contain a credential.
            try await self.restrictTagTraces()
            let change = TagChange(target: confirmedTarget, what: "The write")
            do {
                let pages = try await self.tagIO.writeNDEF(content, to: tag) { backup in
                    try await self.saveBackup(backup)
                    change.began()
                    _ = try await self.reselectConfirmedType2(confirmedTarget)
                }
                self.log("Verified NDEF write across \(pages) user pages")
                self.tagWriteNotice = "The tag was written and verified. Its original memory is in the Vault."
            } catch {
                try change.reportInterruption(error, on: self)
                throw error
            }
            try await self.refreshWrittenType2(tag)
        }
    }

    func lockType2ForGood(confirmedTarget: Type2Target) {
        run("Locking the tag for good", requireRF: true, dropField: true) {
            self.tagWriteNotice = nil
            let tag = try await self.reselectConfirmedType2(confirmedTarget)
            do {
                let result = try await self.tagIO.lockForGood(tag)
                self.tagWriteNotice = result == .written
                    ? "The tag is locked for good." : "This tag was already locked for good."
            } catch {
                // This warning must survive a disconnect, unlike other old-session errors.
                if self.connectionEpoch != confirmedTarget.connectionEpoch,
                   case PM5FeatureError.invalidResponse(let message) = error,
                   message.hasPrefix("The lock didn’t finish, so the tag may be partly locked.") {
                    self.interruptedTagChangeWarning = message
                }
                throw error
            }
        }
    }

    func restoreSavedType2(_ dump: SavedDump, confirmedTarget: Type2Target) {
        run("Writing a saved copy to the tag", requireRF: true, dropField: true) {
            self.tagWriteNotice = nil
            self.interruptedTagChangeWarning = nil
            let tag = try await self.reselectConfirmedType2(confirmedTarget)
            guard let saved = PM5Type2Saved(family: dump.family, bytes: dump.bytes, notes: dump.notes) else {
                throw PM5FeatureError.invalidResponse("This copy can’t be written to a tag.")
            }
            if case .page = saved, !PM5Type2Saved.isSameTag(dump.uid, tag.uid) {
                throw PM5FeatureError.invalidResponse("A saved page can only go back to its original tag.")
            }
            // A raw copy can contain a Wi-Fi credential, including in a single page.
            try await self.restrictTagTraces()
            let change = TagChange(target: confirmedTarget, what: "The copy")
            let result: PM5TagIO.WriteResult
            do {
                result = try await self.tagIO.restore(saved, to: tag) { backup in
                    try await self.saveBackup(backup)
                    change.began()
                    _ = try await self.reselectConfirmedType2(confirmedTarget)
                }
            } catch {
                try change.reportInterruption(error, on: self)
                throw error
            }
            self.tagWriteNotice = result == .written
                ? "The saved copy was written and verified. The original memory is in the Vault."
                : "The tag already matches this copy. Nothing needed writing."
            try await self.refreshWrittenType2(tag)
        }
    }

    func startLinkTag(_ content: PM5NDEFContent) {
        do {
            let image = try PM5EmulatorImage.type2(content: content)
            let payload = try PM5Emulation.hf14aFromEmulatorMemory(tagType: image.tagType)
            let hasCredential: Bool
            if case .wifi = content { hasCredential = true } else { hasCredential = false }
            startRadio(.hfEmulation, command: PM5Command.hf14aSimulate, payload: payload, linkTag: true) {
                if hasCredential { try await self.restrictTagTraces() }
                try await self.loadPreparedEmulatorImage(image, name: "Link tag")
            }
        } catch { errorText = error.localizedDescription }
    }

    /// A change to the tag that may be cut off after it begins. A failure before that point changed nothing,
    /// so it follows the normal error path. A failure after it must be heard even across a disconnect.
    @MainActor
    final class TagChange {
        let target: Type2Target
        let what: String
        private(set) var hasBegun = false

        init(target: Type2Target, what: String) {
            self.target = target
            self.what = what
        }

        func began() { hasBegun = true }

        func reportInterruption(_ error: Error, on model: PM5ViewModel) {
            guard hasBegun else { return }
            model.tagWriteNotice = nil
            if model.connectionEpoch != target.connectionEpoch {
                let reason = error is CancellationError ? "" : " " + error.localizedDescription
                model.interruptedTagChangeWarning = "\(what) to a tag didn’t finish, so the tag may hold incomplete data. "
                    + "Its original memory is in the Vault.\(reason)"
            }
        }
    }

    private func reselectConfirmedType2(_ target: Type2Target) async throws -> ISO14443ATag {
        guard target.connectionEpoch == connectionEpoch else {
            throw PM5FeatureError.invalidResponse("The PM5 connection changed. Check the tag again before writing.")
        }
        let tag = try await selectType2()
        guard PM5Type2Saved.isSameTag(target.uid, tag.uid) else {
            throw PM5FeatureError.invalidResponse("A different tag is on the PM5 now. Check it again before writing.")
        }
        return tag
    }

    private func refreshWrittenType2(_ tag: ISO14443ATag) async throws {
        // The write already verified. Do not replace the latest memory with another tag’s data.
        let reply = try await request(PM5TypeA.reader, payload: PM5TypeA.select(keep: true),
                                      label: "Find the verified tag")
        guard try PM5TagRecognition.parseTypeA(reply) == tag else { return }
        do {
            let capture = try await tagIO.readType2(tag)
            guard try await probeA()?.uid == tag.uid else { return }
            publish(dump: SavedDump(capture), ndefRecords: decodeType2(capture))
        } catch let error as PM5FeatureError {
            // A tag can be lifted partway through the optional full read, too.
            if try await probeA()?.uid == tag.uid { throw error }
        }
    }
}
