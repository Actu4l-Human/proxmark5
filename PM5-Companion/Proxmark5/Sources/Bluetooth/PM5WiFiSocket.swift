import Foundation
import Network

/// The socket boundary; the transport retains ownership of session lifecycle,
/// identity checks, deadlines, and main-queue callback delivery.
protocol PM5WiFiSocket: AnyObject {
    var stateUpdateHandler: ((NWConnection.State) -> Void)? { get set }
    func start(queue: DispatchQueue)
    func cancel()
    func receive(completion: @escaping (Data?, Bool, NWError?) -> Void)
    func send(content: Data, completion: @escaping (NWError?) -> Void)
}

final class PM5NWConnectionSocket: PM5WiFiSocket {
    private let connection: NWConnection
    init(target: PM5NetworkTarget) {
        connection = NWConnection(host: NWEndpoint.Host(target.address),
                                  port: NWEndpoint.Port(rawValue: target.port)!, using: .tcp)
    }
    var stateUpdateHandler: ((NWConnection.State) -> Void)? {
        get { connection.stateUpdateHandler }
        set { connection.stateUpdateHandler = newValue }
    }
    func start(queue: DispatchQueue) { connection.start(queue: queue) }
    func cancel() { connection.cancel() }
    func receive(completion: @escaping (Data?, Bool, NWError?) -> Void) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, complete, error in
            completion(data, complete, error)
        }
    }
    func send(content: Data, completion: @escaping (NWError?) -> Void) {
        connection.send(content: content, completion: .contentProcessed(completion))
    }
}
