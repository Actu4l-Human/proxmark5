import Foundation

@MainActor
extension PM5ViewModel {
    /// Copies the fob's ID to the T5577 on the PM5 and reads the blank back. The engine refuses to write
    /// while the original still answers. The PM5's own watch reports the fobs for both reads.
    /// Stop ends a read at once. Once the ID is being written, Stop takes effect after the write.
    func copyLFTag(_ fob: PM5LFTag) {
        // The watch puts the 125 kHz antenna on, so this counts as RF work like any other.
        run("Copying \(fob.format.name) fob to a blank", requireRF: true, dropField: true) {
            self.tagWriteNotice = nil
            self.lfCopyFormat = fob.format
            defer {
                self.lfCopyFormat = nil
                self.lfCopyRead = nil
            }
            try await self.tagIO.copy(fob) { [weak self] format in
                guard let self else { throw CancellationError() }
                return try await self.readLFFob(of: format)
            }
            self.tagWriteNotice = "Copied. The blank now answers with the same ID."
            self.log("Copied a \(fob.format.name) ID to a blank and read it back")
        }
    }

    /// Starts the format's watch, waits for one fob or a few seconds, then stops and confirms the PM5 is idle.
    private func readLFFob(of format: PM5LFFormat) async throws -> PM5LFTag? {
        guard capabilities?.supports(format.command) == true else {
            throw PM5FeatureError.invalidResponse("This firmware can’t read \(format.name) tags.")
        }
        lfCopyRead = nil
        lfCopyEnded = false
        try await sendControl(format.command)
        let deadline = ContinuousClock.now + .seconds(5)
        while lfCopyRead == nil, !lfCopyEnded, ContinuousClock.now < deadline, isConnected {
            try Task.checkCancellation()
            try await Task.sleep(for: .milliseconds(100))
        }
        guard isConnected else { throw CancellationError() }
        let found = lfCopyRead
        // BREAK_LOOP and field-off end the watch; the ping proves the PM5 is idle again.
        try await sendControl(PM5Command.breakLoop)
        try await sendControl(PM5Command.hfDropField)
        try ensureSuccess(try await request(PM5Wire.Command.ping, label: "Confirm the watch has ended"), context: "Confirm stop")
        return found
    }

    /// A debug line of the PM5's watch, while a copy is reading fobs. At other times the normal watch handles them.
    func noteLFCopyDebugLine(_ value: String) {
        guard lfCopyRead == nil, let format = lfCopyFormat, let tag = PM5LFTagParser.tag(value, format: format) else { return }
        lfCopyRead = tag
    }
}
