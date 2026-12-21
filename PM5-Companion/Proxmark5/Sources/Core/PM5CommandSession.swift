import Foundation

/// Marks a transport failure that happened before any byte was written
/// (link down, not ready, or busy). Framing stays intact, so the session
/// remains usable without a reconnect.
public protocol PM5PreWriteError: Error {}

/// Wraps a transport's synchronous send refusal as a pre-write failure.
public struct PM5PreWriteFailure: Error, LocalizedError, PM5PreWriteError {
    public let underlying: Error
    public init(_ underlying: Error) { self.underlying = underlying }
    public var errorDescription: String? { underlying.localizedDescription }
}

/// The wire has no transaction ID. After a timeout, cancellation or partial
/// write, no subsequent command is safe until a new connection resets framing.
@MainActor
public final class PM5CommandSession {
    public enum SessionError: Error, LocalizedError, Equatable {
        case busy, disconnected, timedOut, unsynchronized
        public var errorDescription: String? {
            switch self {
            case .busy: return "Another PM5 command is active."
            case .disconnected: return "The PM5 connection ended."
            case .timedOut: return "PM5 reply timed out. Reconnect before sending another command."
            case .unsynchronized: return "The PM5 stream is no longer synchronized. Reconnect first."
            }
        }
    }

    public typealias Transmit = (Data, @escaping (Result<Void, Error>) -> Void) -> Void
    private struct Pending {
        let id: UUID
        let command: UInt16
        let matches: (PM5Reply) -> Bool
        let continuation: CheckedContinuation<PM5Reply, Error>
        var reply: PM5Reply?
        var writeFinished = false
    }
    private let transmit: Transmit
    private var pending: Pending?
    private var deadline: Task<Void, Never>?
    public var onDesynchronized: (() -> Void)?
    /// Advisory only: one session object is reused across connections, so a
    /// fresh connection must call reset(); transport teardown supersedes any
    /// value left here by a failed session.
    public private(set) var isSynchronized = true
    public var hasPending: Bool { pending != nil }
    public var pendingCommand: UInt16? { pending?.command }

    public init(transmit: @escaping Transmit) { self.transmit = transmit }

    public func request(_ command: UInt16, payload: Data = Data(), timeout: TimeInterval = 12,
                        matches: @escaping (PM5Reply) -> Bool = { _ in true }) async throws -> PM5Reply {
        try Task.checkCancellation()
        guard isSynchronized else { throw SessionError.unsynchronized }
        guard pending == nil else { throw SessionError.busy }
        guard timeout.isFinite, timeout > 0, timeout <= 300 else { throw PM5FeatureError.invalidLength }
        let packet = try PM5Wire.request(command: command, payload: payload)
        let id = UUID()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                pending = Pending(id: id, command: command, matches: matches, continuation: continuation)
                deadline = Task { [weak self] in
                    do { try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
                    catch { return }
                    self?.fail(id: id, error: SessionError.timedOut)
                }
                transmit(packet) { [weak self] outcome in
                    guard let self, self.pending?.id == id else { return }
                    switch outcome {
                    case .failure(let error):
                        if error is PM5PreWriteError { self.abandon(id: id, error: error) }
                        else { self.fail(id: id, error: error) }
                    case .success:
                        self.pending?.writeFinished = true
                        self.finishIfReady()
                    }
                }
            }
        }, onCancel: {
            Task { @MainActor [weak self] in self?.fail(id: id, error: CancellationError()) }
        })
    }

    @discardableResult
    public func receive(_ reply: PM5Reply) -> Bool {
        guard let p = pending, p.reply == nil, reply.command == p.command,
              reply.status != 0 || p.matches(reply) else { return false }
        pending?.reply = reply
        finishIfReady()
        return true
    }

    private func finishIfReady() {
        guard pending?.writeFinished == true, let reply = pending?.reply else { return }
        finish(.success(reply))
    }

    /// Use only when the transport has disconnected or begun a fresh connection.
    public func reset() {
        finish(.failure(SessionError.disconnected))
        isSynchronized = true
    }

    /// E.g. a malformed download chunk means the current command cannot finish.
    /// With nothing in flight this only marks the stream advisory-dirty; no
    /// spurious desynchronization is reported for an idle session.
    public func invalidate(_ error: Error) {
        isSynchronized = false
        guard pending != nil else { return }
        finish(.failure(error))
        onDesynchronized?()
    }

    /// A pre-write failure never touched the wire: resolve the request
    /// without invalidating framing, so a later request may proceed.
    private func abandon(id: UUID, error: Error) {
        guard pending?.id == id else { return }
        finish(.failure(error))
    }

    private func fail(id: UUID, error: Error) {
        guard pending?.id == id else { return }
        invalidate(error)
    }

    private func finish(_ result: Result<PM5Reply, Error>) {
        deadline?.cancel()
        deadline = nil
        let previous = pending
        pending = nil
        previous?.continuation.resume(with: result)
    }
}
