import Foundation
import PM5Wire

extension PM5USBSession {
    public struct LiveAntennaReading: Equatable, Sendable {
        public let mode: PM5AntennaTuning.Mode
        public let millivolts: UInt32
    }

    public struct TrafficCapture: Identifiable, Sendable {
        public let id = UUID()
        /// The same unwrapped BigBuf bytes as a Companion binary export.
        public let bytes: Data
        public let trace: PM5ProcessedTrace

        public func textReport() -> String {
            var report = "ISO 14443-A traffic · \(trace.records.count) frames\n"
            report += "Time (µs)\tDuration (µs)\tDirection\tBytes\tMeaning\tCRC-A\tParity bytes\n"
            for (frame, analysis) in zip(trace.records, trace.analysis) {
                let time = String(format: "%.2f", analysis.timestampMicroseconds)
                let duration = (analysis.durationIsSaturated ? "≥" : "") + String(format: "%.2f", analysis.durationMicroseconds)
                let direction = frame.fromTag ? "Tag → Reader" : "Reader → Tag"
                report += "\(time)\t\(duration)\t\(direction)\t\(PM5Hex.encode(frame.frame))\t\(analysis.annotation)"
                    + "\t\(analysis.crcA.rawValue)\t\(analysis.parityHex)\n"
            }
            return report
        }
    }

    @MainActor final class ToolState {
        var radioCommand: UInt16?
        var radioReply: PM5Reply?
        var radioWaiter: CheckedContinuation<Void, Never>?
        var traceLength: Int?
        var traceBuffer: PM5ChunkBuffer?
        var traceError: Error?
        var traceProcessing: Task<PM5ProcessedTrace, Error>?

        func wakeRadio() {
            radioWaiter?.resume()
            radioWaiter = nil
        }
    }

    // MARK: - Antenna

    public func measureAntennaSweep() {
        run("Measuring antennas") { [self] in
            try checkTuningSupport(PM5AntennaSweep.command)
            operation?.progress = "The PM5 turns its field off after the sweep."
            antennaSweep = try await withRadioCleanup {
                try PM5AntennaSweep(reply: await request(PM5AntennaSweep.command))
            }
        }
    }

    public func startLiveTuning(_ mode: PM5AntennaTuning.Mode) {
        run("Measuring live antenna voltage", canStop: true) { [self] in
            try checkTuningSupport(mode.command)
            liveAntennaReading = nil
            guard !stopRequested else { return }
            let stoppedByButton = try await withRadioCleanup {
                try await readLiveAntenna(mode)
            }
            if stoppedByButton {
                notice = "Live tuning ended at the PM5."
            } else if stopRequested {
                notice = "Live tuning stopped."
            } else {
                notice = "Reached the 20-second live tuning limit."
            }
        }
    }

    private func checkTuningSupport(_ command: UInt16) throws {
        guard let osVersion, PM5Capabilities.reportsAntennaTuningOS(osVersion) else {
            throw PM5FeatureError.invalidResponse("This PM5’s OS is not reviewed for antenna tools.")
        }
        guard supports(command) else {
            throw PM5FeatureError.invalidResponse("This PM5’s firmware doesn’t include that antenna tool.")
        }
    }

    private func readLiveAntenna(_ mode: PM5AntennaTuning.Mode) async throws -> Bool {
        let deadline = ContinuousClock.now + .seconds(20)
        try mode.checkAcknowledgement(await request(mode.command, payload: mode.payload(for: .start), timeout: 2))
        var stoppedByButton = false
        while !stopRequested && ContinuousClock.now < deadline {
            let reply = try await request(mode.command, payload: mode.payload(for: .sample), timeout: 1.5)
            if reply.status == PM5AntennaTuning.buttonAbortStatus {
                stoppedByButton = true
                break
            }
            let millivolts = try mode.millivolts(reply)
            if !stopRequested { liveAntennaReading = LiveAntennaReading(mode: mode, millivolts: millivolts) }
            let nextSample = min(deadline, ContinuousClock.now + .milliseconds(250))
            try await Task.sleep(until: nextSample)
        }
        // On a button abort the firmware may still send a four-byte sample.
        try mode.checkAcknowledgement(await request(mode.command, payload: mode.payload(for: .off), timeout: 1.5) {
            $0.payload.count != 4
        })
        return stoppedByButton
    }

    // MARK: - Traffic

    public func captureTraffic() {
        run("Recording traffic", canStop: true) { [self] in
            guard supports(PM5Command.hf14aSniff) else {
                throw PM5FeatureError.invalidResponse("This PM5’s firmware can’t record ISO 14443-A traffic.")
            }
            guard !stopRequested else { return }
            guard try await runRadio("Capture traffic", command: PM5Command.hf14aSniff, payload: Data([0]),
                                     completion: PM5Command.hf14aSniff) else {
                throw PM5FeatureError.invalidResponse("The PM5 didn’t confirm this recording. Record it again.")
            }
            operation?.title = "Downloading traffic"
            operation?.canStop = false
            let bytes = try await downloadTraffic()
            operation?.title = "Decoding traffic"
            operation?.progress = ""
            let processing = Task { try await PM5TraceProcessor().process(bytes, asHFA: true) }
            tools.traceProcessing = processing
            defer { tools.traceProcessing = nil }
            let trace = try await processing.value
            guard state == .connected else { return }
            trafficCapture = TrafficCapture(bytes: bytes, trace: trace)
        }
    }

    private func downloadTraffic() async throws -> Data {
        tools.traceLength = nil
        // Ask for status without generating speed-test chunks on the same opcode as trace data.
        try await request(PM5Wire.Command.status, payload: Data(count: 4)).requireSuccess("Read trace size")
        guard let count = tools.traceLength else {
            throw PM5FeatureError.invalidResponse("The PM5 didn’t report a valid trace size.")
        }
        guard count != 0 else { throw PM5FeatureError.invalidResponse("The PM5 didn’t record any frames.") }
        tools.traceBuffer = try PM5ChunkBuffer(byteCount: count)
        defer {
            tools.traceBuffer = nil
            tools.traceError = nil
        }
        operation?.progress = "Downloaded 0 of \(count.formatted()) bytes"
        let reply = try await request(PM5Command.downloadBigBuf, payload: PM5Trace.request(count: UInt32(count)), timeout: 120)
        if let error = tools.traceError { throw error }
        let receipt = try PM5DownloadReceipt(reply: reply, requestedBytes: count)
        guard receipt.reportedTraceLength == count else {
            throw PM5FeatureError.invalidResponse("The trace size changed during transfer. Record it again.")
        }
        guard let bytes = try tools.traceBuffer?.completed() else { throw PM5FeatureError.invalidLength }
        return bytes
    }

    // MARK: - Emulation

    public func loadEmulatorImage(_ memory: MemoryFile) {
        run("Loading test image", canStop: true) { [self] in
            guard !stopRequested else { return }
            guard memory.family == "NFC Type 2" else {
                throw PM5FeatureError.invalidResponse("Choose an NFC Type 2 memory file.")
            }
            try await loadAndVerify(PM5EmulatorImage.type2(dump: memory.bytes), named: memory.name)
        }
    }

    public func startLoadedEmulation() {
        guard let image = verifiedEmulator else { return }
        run("Emulating test tag", canStop: true, usesLoadedEmulator: true) { [self] in
            try await emulateLoaded(tagType: image.tagType)
        }
    }

    public func emulate(_ image: PM5EmulatorImage.Image, named name: String) {
        run("Loading test image", canStop: true) { [self] in
            guard !stopRequested else { return }
            try await loadAndVerify(image, named: name)
            if verifiedEmulator != nil { try await emulateLoaded(tagType: image.tagType) }
        }
    }

    private func loadAndVerify(_ image: PM5EmulatorImage.Image, named name: String) async throws {
        guard let capabilities, supports(PM5EmulatorImage.memset), supports(PM5EmulatorImage.memget),
              supports(PM5Command.hf14aSimulate) else {
            throw PM5FeatureError.invalidResponse("This PM5’s firmware can’t emulate an NFC Type 2 test image.")
        }
        let stoppableIO = PM5TagIO(request: { [self] command, payload, _, timeout in
            // Stop between frames; cancelling a pending request would desynchronize USB.
            guard !stopRequested else { throw CancellationError() }
            return try await request(command, payload: payload, timeout: timeout)
        }, progress: { [self] in
            if !stopRequested { operation?.progress = $0 }
        })
        do { try await stoppableIO.loadEmulator(image, emulatorBytes: capabilities.emulatorBytes) }
        catch is CancellationError where stopRequested { return }
        if !stopRequested && state == .connected { verifiedEmulator = (name, image.tagType) }
    }

    private func emulateLoaded(tagType: UInt8) async throws {
        guard !stopRequested else { return }
        operation?.title = "Emulating test tag"
        let payload = try PM5Emulation.hf14aFromEmulatorMemory(tagType: tagType)
        // A reader can modify emulator memory, so each start consumes its verification.
        defer { verifiedEmulator = nil }
        // The pinned firmware uses MIFARE_SIMULATE for completion of HF14A_SIMULATE.
        _ = try await runRadio("Emulate test tag", command: PM5Command.hf14aSimulate, payload: payload, completion: 0x0610)
        notice = "Emulation ended."
    }

    // MARK: - Foreground RF lifecycle

    private func runRadio(_ title: String, command: UInt16, payload: Data, completion: UInt16) async throws -> Bool {
        tools.radioCommand = completion
        tools.radioReply = nil
        defer {
            tools.radioCommand = nil
            tools.radioReply = nil
        }
        try await withRadioCleanup {
            try await sendControl(command, payload: payload)
            if !stopRequested, state == .connected, tools.radioReply == nil {
                await withCheckedContinuation { tools.radioWaiter = $0 }
            }
        }
        // BREAK_LOOP may produce the terminal reply before the fresh pong.
        guard let reply = tools.radioReply else { return false }
        if reply.status != PM5AntennaTuning.buttonAbortStatus { try reply.requireSuccess(title) }
        return true
    }

    private func withRadioCleanup<Value>(_ work: () async throws -> Value) async throws -> Value {
        // Don't let a failed RF request skip shutdown, or start a new operation before the PM5 answers.
        let outcome: Result<Value, Error>
        do { outcome = .success(try await work()) } catch { outcome = .failure(error) }
        guard state == .connected else { throw PM5CommandSession.SessionError.disconnected }
        do { try await turnFieldOff() }
        catch {
            if state == .connected { endUnconfirmedRF("Couldn’t confirm the antenna switched off. Reconnect the PM5.") }
            throw error
        }
        return try outcome.get()
    }

    func receiveToolReply(_ reply: PM5Reply, pendingCommand: UInt16?) -> Bool {
        if reply.payload.isEmpty,
           reply.command == tools.radioCommand ||
           (tools.radioCommand == 0x0610 && reply.command == PM5Command.hf14aSimulate && reply.status != 0) {
            tools.radioReply = reply
            tools.wakeRadio()
            return true
        }
        if pendingCommand == PM5Wire.Command.status, let text = reply.debugText,
           let count = PM5Trace.reportedLength(in: text, maximumBufferBytes: capabilities?.bigBufferBytes ?? 0) {
            tools.traceLength = count
            return true
        }
        if reply.command == PM5Command.downloadedBigBuf {
            if pendingCommand == PM5Command.downloadBigBuf, tools.traceError == nil {
                do {
                    try tools.traceBuffer?.ingest(reply)
                    if let received = tools.traceBuffer?.bytesReceived, let count = tools.traceBuffer?.count {
                        operation?.progress = "Downloaded \(received.formatted()) of \(count.formatted()) bytes"
                    }
                } catch { tools.traceError = error }
            }
            return true
        }
        return false
    }
}
