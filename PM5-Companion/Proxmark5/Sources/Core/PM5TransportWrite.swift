import Foundation

/// A single serialized byte-stream write, shared by BLE and TCP transports.
/// Access from the transport's owning queue. Completion means the local transport
/// accepted the bytes; only a PM5 protocol reply confirms command execution.
final class PM5TransportWrite {
    private struct Pending {
        let id = UUID()
        let data: Data
        let maximumChunkLength: Int
        let requiresAcknowledgment: Bool
        let completion: (Result<Void, Error>) -> Void
        var offset = 0
        var awaitingAcknowledgment = false
    }

    private var pending: Pending?
    var id: UUID? { pending?.id }
    var isComplete: Bool {
        guard let pending else { return false }
        return pending.offset == pending.data.count && !pending.awaitingAcknowledgment
    }

    func begin(_ data: Data, maximumChunkLength: Int, requiresAcknowledgment: Bool,
               completion: @escaping (Result<Void, Error>) -> Void) -> UUID? {
        guard pending == nil else { return nil }
        precondition(maximumChunkLength > 0)
        // Data slices can retain a nonzero startIndex. Normalize once so chunk
        // boundaries are offsets into exactly the caller's bytes.
        pending = Pending(data: Data(data), maximumChunkLength: maximumChunkLength,
                          requiresAcknowledgment: requiresAcknowledgment, completion: completion)
        return pending?.id
    }

    func nextChunk(for id: UUID, canSend: Bool = true) -> Data? {
        guard var current = pending, current.id == id, canSend,
              !current.awaitingAcknowledgment, current.offset < current.data.count else { return nil }
        let length = min(current.maximumChunkLength, current.data.count - current.offset)
        let end = current.offset + length
        let chunk = Data(current.data[current.offset..<end])
        current.offset = end
        current.awaitingAcknowledgment = current.requiresAcknowledgment
        pending = current
        return chunk
    }

    @discardableResult
    func acknowledge(for id: UUID) -> Bool {
        guard pending?.id == id, pending?.awaitingAcknowledgment == true else { return false }
        pending?.awaitingAcknowledgment = false
        return true
    }

    func finish(_ id: UUID, with result: Result<Void, Error>) {
        guard let current = pending, current.id == id else { return }
        // Clear before invoking user code: completion may enqueue another write.
        pending = nil
        current.completion(result)
    }

    func cancel(with error: Error) {
        guard let id else { return }
        finish(id, with: .failure(error))
    }
}
