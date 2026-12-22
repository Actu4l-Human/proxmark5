import Foundation
import PM5Wire

extension PM5USBSession {
    /// What the tag on the PM5 said about itself. Nil until it has been read, or for a tag that says nothing.
    /// What the tag on the PM5 said about itself. Nil until it has been read, or for a tag that says nothing.
    /// Reads the model, lock state and factory signature of the tag on the PM5. Nothing is written.
    public func readDetails() {
        guard let tag else { return }
        run("Reading tag details") { [self] in
            switch tag {
            case .typeA(let found):
                guard let current = try await io.probeA(), current.uid == found.uid else {
                    throw PM5FeatureError.invalidResponse("The tag changed. Find the tag again.")
                }
                self.tag = .typeA(current)
                tagDetails = try await io.details(of: current)
            case .typeV(let found):
                guard let current = try await io.probeV(), current.uid == found.uid else {
                    throw PM5FeatureError.invalidResponse("The tag changed. Find the tag again.")
                }
                self.tag = .typeV(current)
                tagDetails = try await io.details(of: current)
            case .lf, .other:
                tagDetails = nil
            }
        }
    }

    /// Makes the NTAG on the PM5 read-only for good. Nobody, the owner included, can undo this.
    public func lockForGood(_ uid: String) {
        run("Locking the tag") { [self] in
            let selected = try await io.selectType2()
            guard selected.uid == uid else {
                throw PM5FeatureError.invalidResponse("A different tag is on the PM5 now, so nothing was changed. Find the tag again.")
            }
            do {
                if try await io.lockForGood(selected) == .unchanged {
                    notice = "This tag was already locked. Nothing was changed."
                } else {
                    notice = "Locked for good. Phones can still read it."
                }
            } catch let failure as PM5FeatureError {
                // The engine's message already says the tag may be partly locked. Keep it across a disconnect.
                if case .invalidResponse(let text) = failure, text.hasPrefix("The lock didn’t finish") { throw IncompleteLock(message: text) }
                throw failure
            }
            tagDetails = try? await io.details(of: selected)
        }
    }

    /// Writes the fob's ID to the T5577 on the PM5, then reads it back. Stop before the write writes nothing.
    /// Stop once the write has started takes effect after it, and the blank then holds the ID unchecked.
    public func copyFob(_ fob: PM5LFTag) {
        run("Copying the fob", canStop: true) { [self] in
            var hasWritten = false
            do {
                try await io.copy(fob) { [self] format in
                    let found = try await self.readFob(of: format, for: .seconds(4))
                    // Stop ends the read that was running, so check it again now that the read is over.
                    try Task.checkCancellation()
                    if self.stopRequested { throw CancellationError() }
                    return found
                } onWrite: { hasWritten = true }
            } catch is CancellationError where stopRequested {
                throw StoppedCopy(hasWritten: hasWritten)
            }
            notice = "Copied. The blank now answers with the same ID."
            // The copied fob is still on the PM5, so show it as the found tag.
            tag = try await readFob(of: fob.format, for: .seconds(2)).map(PM5USBSession.Tag.lf)
        }
    }

    /// Stop during a copy. The outcome depends on whether the ID had been written when Stop arrived.
    struct StoppedCopy: LocalizedError {
        let hasWritten: Bool
        var errorDescription: String? {
            hasWritten ? "Stopped after the ID was written, before the blank could be checked. Read the blank to see whether it took the ID."
                : "Stopped. Nothing was written to the blank."
        }
    }

    /// Watches for a fob of one format for a few seconds, the way Watch does, then switches the antenna off.
    /// Returns the fob that answered, or nil if none did.
    func readFob(of format: PM5LFFormat, for duration: Duration) async throws -> PM5LFTag? {
        guard supports(format.command) else {
            throw PM5FeatureError.invalidResponse("This firmware can’t read \(format.name) tags.")
        }
        tag = nil
        watching = format
        defer { watching = nil }
        try await sendControl(format.command)
        let deadline = ContinuousClock.now + duration
        while ContinuousClock.now < deadline, state == .connected {
            try await Task.sleep(for: .milliseconds(100))
            // The PM5 ends its own monitor when its button is pressed.
            if watching == nil { break }
            if tag != nil { break }
        }
        watching = nil
        if state == .connected { try await turnFieldOff() }
        return tag.flatMap { if case .lf(let fob) = $0, fob.format == format { return fob } else { return nil } }
    }
}
