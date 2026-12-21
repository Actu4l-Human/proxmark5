import Foundation

/// Owns the raw stream during a flash. The transport already bounds each send
/// and completes pending writes on disconnect, independently of incoming ACKs.
@MainActor final class PM5TransportFlashLink: PM5FlashLink {
    private typealias FlashError = PM5OSFlasher.FlashError
    private enum State { case closed, opening, open }
    private var state: State
    private let openTransport: () -> Bool
    private let closeTransport: () -> Void
    private let sendBytes: (Data, @escaping (Result<Void, Error>) -> Void) -> Void
    private var decoder = PM5FlashDecoder()
    private var pending: ArraySlice<PM5FlashReply> = []
    private var waiter: CheckedContinuation<Void, Error>?
    private var deadline: Task<Void, Never>?
    private var waitID = 0
    private var loss = FlashError.linkLost("The PM5 connection closed.")

    init(isOpen: Bool, openTransport: @escaping () -> Bool, closeTransport: @escaping () -> Void,
         sendBytes: @escaping (Data, @escaping (Result<Void, Error>) -> Void) -> Void) {
        self.state = isOpen ? .open : .closed
        self.openTransport = openTransport
        self.closeTransport = closeTransport
        self.sendBytes = sendBytes
    }

    func open(timeout: TimeInterval) async throws {
        guard state == .closed else { return }
        discardPending()
        state = .opening
        do {
            try await wait(timeout, message: "PM5 did not reconnect.") {
                if !self.openTransport() {
                    self.transportDisconnected("The PM5 is not reachable on this connection.")
                }
            }
            guard state == .open else { throw loss }
        } catch {
            close()
            throw error
        }
    }

    func close() {
        guard state != .closed else { return }
        state = .closed
        resolve(.failure(loss))
        discardPending()
        closeTransport()
    }

    func send(_ frame: Data) async throws {
        guard state == .open else { throw loss }
        try await withCheckedThrowingContinuation { continuation in
            sendBytes(frame) { continuation.resume(with: $0) }
        }
    }

    func next(timeout: TimeInterval) async throws -> PM5FlashReply {
        guard state == .open else { throw loss }
        if pending.isEmpty { try await wait(timeout, message: "PM5 bootloader response timed out.") }
        guard state == .open, let reply = pending.popFirst() else { throw loss }
        return reply
    }

    func discardPending() {
        decoder.reset()
        pending.removeAll(keepingCapacity: true)
    }

    func transportReady() {
        guard state == .opening else { return }
        state = .open
        resolve(.success(()))
    }

    func transportDisconnected(_ reason: String?) {
        guard state != .closed else { return }
        state = .closed
        loss = .linkLost(reason ?? "The PM5 connection closed.")
        resolve(.failure(loss))
        discardPending()
    }

    func transportBytes(_ data: Data) {
        guard state == .open else { return }
        pending.append(contentsOf: decoder.append(data))
        if !pending.isEmpty { resolve(.success(())) }
    }

    private func wait(_ timeout: TimeInterval, message: String, start: () -> Void = {}) async throws {
        precondition(waiter == nil)
        waitID &+= 1
        let id = waitID
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                waiter = continuation
                deadline = Task { [weak self] in
                    do { try await Task.sleep(for: .seconds(timeout)) } catch { return }
                    guard let self, self.waitID == id else { return }
                    self.resolve(.failure(FlashError.timeout(message)))
                }
                start() // A transport can synchronously report ready or disconnected.
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.waitID == id else { return }
                self.resolve(.failure(CancellationError()))
            }
        }
    }

    private func resolve(_ result: Result<Void, Error>) {
        deadline?.cancel()
        deadline = nil
        let continuation = waiter
        waiter = nil
        continuation?.resume(with: result)
    }
}
