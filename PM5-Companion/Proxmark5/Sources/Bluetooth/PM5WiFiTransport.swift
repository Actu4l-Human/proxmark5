import Foundation
import Network

/// Native Wi-Fi transport to the BWM's TCP listener (default 18888).
/// No bridge, relay, SSH, Internet service, or desktop is involved.
/// WARNING: The stock BWM TCP service is unauthenticated and unencrypted.
@MainActor
final class PM5WiFiTransport {
    enum State: Equatable {
        case connecting
        case ready
        case disconnected(String?)
    }

    private let queue = DispatchQueue(label: "PM5.WiFi.Socket", qos: .userInitiated)
    private var connection: (any PM5WiFiSocket)?
    private let socketFactory: (PM5NetworkTarget) -> any PM5WiFiSocket
    private let connectionTimeoutNanoseconds: UInt64
    private let writeTimeoutNanoseconds: UInt64
    private var connectionTimeout: Task<Void, Never>?
    private var writeTimeout: Task<Void, Never>?
    private let write = PM5TransportWrite()
    // The initial state never publishes: didSet only fires on change, and no
    // code path returns the transport to a pre-connection state.
    private(set) var state: State = .disconnected(nil) {
        didSet { onStateChange?(state) }
    }
    var onStateChange: ((State) -> Void)?
    var onReady: (() -> Void)?
    var onBytes: ((Data) -> Void)?
    var onDisconnect: ((String?) -> Void)?

    init(connectionTimeoutNanoseconds: UInt64 = 15_000_000_000,
         writeTimeoutNanoseconds: UInt64 = 10_000_000_000,
         socketFactory: @escaping (PM5NetworkTarget) -> any PM5WiFiSocket = { PM5NWConnectionSocket(target: $0) }) {
        self.connectionTimeoutNanoseconds = connectionTimeoutNanoseconds
        self.writeTimeoutNanoseconds = writeTimeoutNanoseconds
        self.socketFactory = socketFactory
    }

    func connect(to target: PM5NetworkTarget) {
        disconnect(notify: false)
        let socket = socketFactory(target)
        let timeout = connectionTimeoutNanoseconds
        connection = socket
        state = .connecting
        connectionTimeout = Task { [weak self, weak socket] in
            do { try await Task.sleep(nanoseconds: timeout) }
            catch { return }
            guard let self, let socket, self.connection === socket, self.state == .connecting else { return }
            self.disconnect(reason: "PM5 Wi-Fi connection timed out. Check the BWM address and Wi-Fi network.")
        }
        socket.stateUpdateHandler = { [weak self, weak socket] newState in
            DispatchQueue.main.async { [weak self, weak socket] in
                guard let self, let socket, self.connection === socket else { return }
                switch newState {
                case .ready:
                    guard self.state != .ready else { return }
                    self.connectionTimeout?.cancel()
                    self.connectionTimeout = nil
                    self.state = .ready
                    self.onReady?()
                    // A ready callback can synchronously close the connection.
                    guard self.connection === socket else { return }
                    self.readNext(socket)
                case .failed(let error):
                    self.disconnect(reason: error.localizedDescription, writeError: error)
                case .waiting(let error):
                    // Initial waits are bounded by the connect deadline. Losing
                    // the network after readiness ends the command session.
                    if self.state == .ready {
                        self.disconnect(reason: error.localizedDescription, writeError: error)
                    }
                case .cancelled:
                    self.disconnect(reason: "Wi-Fi socket was closed")
                default: break
                }
            }
        }
        socket.start(queue: queue)
    }

    private func readNext(_ socket: any PM5WiFiSocket) {
        guard connection === socket, state == .ready else { return }
        socket.receive { [weak self, weak socket] bytes, isComplete, error in
            DispatchQueue.main.async { [weak self, weak socket] in
                guard let self, let socket, self.connection === socket else { return }
                if let bytes, !bytes.isEmpty { self.onBytes?(bytes) }
                // Deliver final bytes first, but never let an old receive close
                // a replacement connection started by its onBytes callback.
                guard self.connection === socket else { return }
                if let error { self.disconnect(reason: error.localizedDescription, writeError: error) }
                else if isComplete { self.disconnect(reason: "The Proxmark5 Wi-Fi connection closed") }
                else { self.readNext(socket) }
            }
        }
    }

    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard state == .ready, let socket = connection else {
            completion(.failure(PM5PreWriteFailure(SocketError.notConnected)))
            return
        }
        guard let id = write.begin(data, maximumChunkLength: max(1, data.count),
                                   requiresAcknowledgment: true, completion: completion) else {
            completion(.failure(PM5PreWriteFailure(SocketError.busy)))
            return
        }
        guard let bytes = write.nextChunk(for: id) else {
            write.finish(id, with: .success(()))
            return
        }
        let timeout = writeTimeoutNanoseconds
        writeTimeout = Task { [weak self, weak socket] in
            do { try await Task.sleep(nanoseconds: timeout) }
            catch { return }
            guard let self, let socket, self.connection === socket, self.write.id == id else { return }
            self.disconnect(reason: SocketError.writeTimedOut.localizedDescription,
                            writeError: SocketError.writeTimedOut)
        }
        socket.send(content: bytes, completion: { [weak self, weak socket] error in
            DispatchQueue.main.async { [weak self, weak socket] in
                guard let self, let socket, self.connection === socket, self.write.id == id else { return }
                if let error {
                    // A failed send may have delivered a partial NG frame.
                    self.disconnect(reason: error.localizedDescription, writeError: error)
                } else {
                    self.writeTimeout?.cancel()
                    self.writeTimeout = nil
                    self.write.finish(id, with: .success(()))
                }
            }
        })
    }

    func disconnect(reason: String? = nil, notify: Bool = true) {
        disconnect(reason: reason, notify: notify, writeError: SocketError.notConnected)
    }

    private func disconnect(reason: String?, notify: Bool = true, writeError: Error) {
        let prior = connection
        connection = nil
        connectionTimeout?.cancel()
        connectionTimeout = nil
        writeTimeout?.cancel()
        writeTimeout = nil
        prior?.stateUpdateHandler = nil
        prior?.cancel()
        // NWConnection does not promise prompt send callbacks on cancellation.
        // Resolve the accepted send exactly once before releasing this session;
        // a re-entrant disconnect from that completion must not overwrite the
        // reason, so the terminal state is assigned last.
        write.cancel(with: writeError)
        state = .disconnected(reason)
        if notify && prior != nil { onDisconnect?(reason) }
    }

    enum SocketError: LocalizedError {
        case notConnected, busy, writeTimedOut
        var errorDescription: String? {
            switch self {
            case .notConnected: return "PM5 Wi-Fi connection is not ready."
            case .busy: return "A Wi-Fi write is already in progress."
            case .writeTimedOut: return "The PM5 Wi-Fi write timed out. Reconnect before retrying."
            }
        }
    }
}
