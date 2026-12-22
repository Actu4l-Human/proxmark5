import Foundation
import Observation
import PM5Wire

/// A USB connection to one PM5 and the tag operation running on it. The PM5 accepts one
/// foreground command at a time, so operations never overlap.
@MainActor
@Observable
public final class PM5USBSession {
    public enum State: Sendable { case disconnected, connecting, connected }

    public enum Tag: Equatable {
        case typeA(ISO14443ATag), typeV(PM5TypeVTag), lf(PM5LFTag), other(PM5OtherCard)

        public var uid: String {
            switch self {
            case .typeA(let tag): return tag.uid
            case .typeV(let tag): return tag.uid
            case .lf(let tag): return tag.id
            case .other(let card): return card.id
            }
        }

        public var kind: String {
            switch self {
            case .typeA(let tag):
                if tag.sak == "00" { return "NFC Type 2 (NTAG or Ultralight)" }
                return classicSize == nil ? "ISO 14443-A" : "MIFARE Classic"
            case .typeV: return "ISO 15693 (NFC-V)"
            case .lf(let tag): return "\(tag.format.name) · 125 kHz"
            case .other(let card): return card.family.name
            }
        }

        public var isType2: Bool { if case .typeA(let tag) = self { return tag.sak == "00" } else { return false } }
        public var isTypeV: Bool { if case .typeV = self { return true } else { return false } }
        public var classicSize: PM5MifareClassic.Size? {
            guard case .typeA(let tag) = self, let sak = UInt8(tag.sak, radix: 16) else { return nil }
            return PM5MifareClassic.Size(sak: sak)
        }
    }

    /// A change to a tag that began and did not finish. It is reported even after a disconnect,
    /// because the tag is left in that state whatever happens to the link.
    struct IncompleteWrite: LocalizedError {
        let reason: Error
        var errorDescription: String? {
            "The write didn’t finish, so the tag may hold incomplete data. \(reason.localizedDescription) "
                + "Its original memory was saved before writing."
        }
    }

    /// A lock that did not finish. The tag may be partly locked, and locking it again completes it.
    struct IncompleteLock: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    public struct Operation: Equatable, Sendable {
        public internal(set) var title: String
        public internal(set) var progress = ""
        public internal(set) var canStop: Bool
    }

    public private(set) var state = State.disconnected
    public internal(set) var operation: Operation?
    public private(set) var osVersion: String?
    public internal(set) var tag: Tag?
    /// What the last tag said about itself: model, lock state and factory signature where it has one.
    public internal(set) var tagDetails: PM5TagDetails?
    /// The latest memory read. It stays available after the PM5 is disconnected.
    public internal(set) var capture: MemoryFile?
    /// Where the tag's memory was saved before the latest operation, if that was a write.
    public internal(set) var backup: URL?
    public internal(set) var problem: String?
    public internal(set) var notice: String?
    public internal(set) var antennaSweep: PM5AntennaSweep?
    public internal(set) var liveAntennaReading: LiveAntennaReading?
    public internal(set) var trafficCapture: TrafficCapture?
    public var loadedEmulatorImage: String? { verifiedEmulator?.name }
    var verifiedEmulator: (name: String, tagType: UInt8)?

    @ObservationIgnored let backupFolder: URL
    @ObservationIgnored let tools = ToolState()
    @ObservationIgnored private var transport: PM5USBTransport?
    @ObservationIgnored private var decoder = PM5FrameDecoder()
    @ObservationIgnored private(set) var capabilities: PM5Capabilities?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private(set) var stopRequested = false
    @ObservationIgnored var watching: PM5LFFormat?
    @ObservationIgnored private var watchEnd: CheckedContinuation<Void, Never>?
    @ObservationIgnored private lazy var commands: PM5CommandSession = {
        let commands = PM5CommandSession { [weak self] data, completion in
            guard let transport = self?.transport else {
                completion(.failure(PM5PreWriteFailure(PM5CommandSession.SessionError.disconnected)))
                return
            }
            transport.send(data, completion: completion)
        }
        commands.onDesynchronized = { [weak self] in
            self?.endUnconfirmedRF("The PM5 stopped answering. Reconnect it and try again.")
        }
        return commands
    }()

    public init(backupFolder: URL) { self.backupFolder = backupFolder }

    var io: PM5TagIO {
        PM5TagIO(request: { [unowned self] command, payload, _, timeout in
            try await request(command, payload: payload, timeout: timeout)
        }, progress: { [unowned self] in operation?.progress = $0 })
    }

    // MARK: - Connection

    public func connect(over transport: PM5USBTransport) async {
        await task?.value // An operation cut off by an unplugged cable may still be winding down.
        guard state == .disconnected else { return }
        state = .connecting
        problem = nil
        notice = nil
        backup = nil
        tag = nil
        self.transport = transport
        decoder.reset()
        commands.reset()
        transport.onBytes = { [weak self] in self?.receive($0) }
        transport.onDisconnect = { [weak self] in self?.end($0) }
        do {
            try transport.open()
            // An earlier program may have left a monitor or the antenna on. Both are harmless when idle.
            try await turnFieldOff()
            osVersion = try PM5DeviceInfo(response: await request(PM5Wire.Command.version)).version
            let capabilities = try PM5Capabilities(reply: await request(PM5Command.capabilities))
            guard capabilities.supportsRFProtocol else {
                throw PM5FeatureError.invalidResponse("This device isn’t a PM5 with supported firmware.")
            }
            self.capabilities = capabilities
            // The PM5 switches its antenna off by itself after ten idle seconds, even if this app is gone.
            try await request(0x011A, payload: Data(PM5Wire.le32(10_000))).requireSuccess("Antenna timeout")
            guard state == .connecting else { return }
            state = .connected
        } catch {
            if state == .connecting { end(error.localizedDescription) }
        }
    }

    /// Stops or finishes the current operation, turns the antenna off and releases the USB port.
    public func disconnect() async {
        stop()
        await task?.value
        end(nil)
    }

    private func end(_ reason: String?) {
        guard state != .disconnected else { return }
        state = .disconnected
        transport?.close()
        transport = nil
        capabilities = nil
        osVersion = nil
        tag = nil
        commands.reset()
        endWatch()
        tools.wakeRadio()
        tools.traceProcessing?.cancel()
        verifiedEmulator = nil
        problem = reason
    }

    // MARK: - Tag operations

    /// Looks for a tag until one answers: ISO 14443-A, ISO 15693, then the other card families this app can name.
    public func findTag() {
        run("Looking for a tag", canStop: true) { [self] in
            tag = nil
            tagDetails = nil
            let deadline = ContinuousClock.now + .seconds(60)
            while !stopRequested, state == .connected {
                if supports(PM5TypeA.reader), let found = try await io.probeA() { tag = .typeA(found); return }
                if stopRequested { return }
                if supports(PM5Command.hf15Command), let found = try await io.probeV() { tag = .typeV(found); return }
                if stopRequested { return }
                for family in PM5OtherCard.Family.allCases where supports(family.command) {
                    if let card = try await io.probe(family) { tag = .other(card); return }
                    if stopRequested { return }
                }
                guard ContinuousClock.now < deadline else {
                    throw PM5FeatureError.invalidResponse("No tag found in 60 seconds. Place it flat on the PM5 and try again.")
                }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
    }

    /// Reports 125 kHz tags of one format until stopped.
    public func watch(_ format: PM5LFFormat) {
        run("Watching for \(format.name) tags", canStop: true) { [self] in
            guard supports(format.command) else {
                throw PM5FeatureError.invalidResponse("This firmware can’t read \(format.name) tags.")
            }
            tag = nil
            tagDetails = nil
            watching = format
            defer { watching = nil }
            try await sendControl(format.command)
            // Stop or an unplugged cable may already have ended the watch.
            if watching != nil { await withCheckedContinuation { watchEnd = $0 } }
            if state == .connected { try await turnFieldOff() }
        }
    }

    /// Reads the tag on the PM5 now, which may not be the one found earlier.
    public func readMemory() {
        guard let tag, tag.isType2 || tag.isTypeV else { return }
        run("Reading the tag") { [self] in
            tagDetails = nil
            if tag.isType2 {
                let selected = try await io.selectType2()
                self.tag = .typeA(selected)
                capture = MemoryFile(try await io.readType2(selected))
            } else {
                guard let selected = try await io.probeV() else { throw PM5FeatureError.invalidResponse("No ISO 15693 tag found") }
                self.tag = .typeV(selected)
                capture = MemoryFile(try await io.readTypeV(selected))
            }
        }
    }

    public func readClassic(key: Data, keyType: PM5MifareClassic.KeyType) {
        run("Reading the card") { [self] in
            guard let card = try await io.probeA(), let size = Tag.typeA(card).classicSize else {
                throw PM5FeatureError.invalidResponse("No MIFARE Classic card found")
            }
            tag = .typeA(card)
            tagDetails = nil
            capture = MemoryFile(try await io.readClassic(card, size: size, key: key, keyType: keyType))
        }
    }

    /// Saves the memory of the tag with this UID, writes the record, verifies it, then reads the tag back.
    public func write(_ content: PM5NDEFContent, toTag uid: String) {
        run("Writing the tag") { [self] in
            let selected = try await io.selectType2()
            guard selected.uid == uid else {
                throw PM5FeatureError.invalidResponse("A different tag is on the PM5 now, so nothing was written. Find the tag again.")
            }
            do {
                _ = try await io.writeNDEF(content, to: selected) { self.backup = try MemoryFile($0).save(in: self.backupFolder) }
            } catch {
                throw backup == nil ? error : IncompleteWrite(reason: error)
            }
            notice = "Written and verified."
            // The write is already verified, so a tag lifted now is not a problem.
            capture = (try? await io.readType2(selected)).map { MemoryFile($0) }
            tagDetails = try? await io.details(of: selected)
        }
    }

    /// Puts a saved copy back on the tag with this UID. Its memory is saved on this Mac first.
    /// `fromUID` is the tag the copy was read from: a single saved page may only go back to that tag.
    public func restore(_ saved: PM5Type2Saved, fromUID: String, toTag uid: String) {
        run("Writing the saved copy") { [self] in
            let selected = try await io.selectType2()
            guard selected.uid == uid else {
                throw PM5FeatureError.invalidResponse("A different tag is on the PM5 now, so nothing was written. Find the tag again.")
            }
            if case .page = saved, !PM5Type2Saved.isSameTag(fromUID, uid) {
                throw PM5FeatureError.invalidResponse("A single saved page can only go back to the tag it came from.")
            }
            do {
                if try await io.restore(saved, to: selected, backup: { self.backup = try MemoryFile($0).save(in: self.backupFolder) }) == .unchanged {
                    notice = "The tag already holds this copy. Nothing was written."
                } else {
                    notice = "The copy is back on the tag, and it was read back to check."
                }
            } catch {
                throw backup == nil ? error : IncompleteWrite(reason: error)
            }
            // The write is already verified, so a tag lifted now is not a problem.
            capture = (try? await io.readType2(selected)).map { MemoryFile($0) }
            tagDetails = try? await io.details(of: selected)
        }
    }

    public func stop() {
        guard operation?.canStop == true else { return }
        stopRequested = true
        operation?.canStop = false
        operation?.title = "Stopping"
        endWatch()
        tools.wakeRadio()
    }

    func run(_ title: String, canStop: Bool = false, usesLoadedEmulator: Bool = false, _ work: @escaping () async throws -> Void) {
        guard state == .connected, operation == nil else { return }
        problem = nil
        notice = nil
        backup = nil
        if !usesLoadedEmulator { verifiedEmulator = nil }
        stopRequested = false
        operation = Operation(title: title, canStop: canStop)
        task = Task {
            do { try await work() }
            catch { if state == .connected || error is IncompleteWrite || error is IncompleteLock {
                problem = error.localizedDescription
            } }
            if state == .connected { try? await sendControl(PM5Command.hfDropField) }
            operation = nil
            task = nil
        }
    }

    // MARK: - Commands

    func supports(_ command: UInt16) -> Bool { capabilities?.supports(command) == true }

    func request(_ command: UInt16, payload: Data = Data(), timeout: TimeInterval = 12,
                         matches: @escaping (PM5Reply) -> Bool = { _ in true }) async throws -> PM5Reply {
        if let capabilities, !capabilities.supports(command) {
            throw PM5FeatureError.invalidResponse("This PM5’s firmware doesn’t include that feature.")
        }
        return try await commands.request(command, payload: payload, timeout: timeout, matches: matches)
    }

    /// Break and field-off have no reply, so a fresh ping proves the PM5 processed them and is idle.
    func turnFieldOff() async throws {
        try await sendControl(PM5Command.breakLoop)
        try await sendControl(PM5Command.hfDropField)
        let challenge = Data(UUID().uuidString.utf8)
        try await request(PM5Wire.Command.ping, payload: challenge) { $0.payload == challenge }.requireSuccess("Ping")
    }

    func endUnconfirmedRF(_ reason: String) {
        // These controls don't need a synchronized reply stream. The serial transport
        // drains queued writes before closing, so try to switch off even on timeout.
        if let transport {
            for command in [PM5Command.breakLoop, PM5Command.hfDropField] {
                if let frame = try? PM5Wire.request(command: command) { transport.send(frame) { _ in } }
            }
        }
        end(reason)
    }

    func sendControl(_ command: UInt16, payload: Data = Data()) async throws {
        guard let transport else { throw PM5CommandSession.SessionError.disconnected }
        let frame = try PM5Wire.request(command: command, payload: payload)
        try await withCheckedThrowingContinuation { (sent: CheckedContinuation<Void, Error>) in
            transport.send(frame) { sent.resume(with: $0) }
        }
    }

    private func receive(_ bytes: Data) {
        for reply in decoder.append(bytes) where !commands.receive(reply) {
            if receiveToolReply(reply, pendingCommand: commands.pendingCommand) { continue }
            guard let watching else { continue }
            if let text = reply.debugText, let found = PM5LFTagParser.tag(text, format: watching) { tag = .lf(found) }
            // The PM5 ends its own monitor when its button is pressed.
            else if reply.command == watching.command { endWatch() }
        }
    }

    private func endWatch() {
        watching = nil
        watchEnd?.resume()
        watchEnd = nil
    }
}
