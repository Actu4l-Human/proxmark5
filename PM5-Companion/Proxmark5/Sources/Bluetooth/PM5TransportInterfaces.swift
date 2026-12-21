import Foundation

/// Main-actor interfaces let orchestration tests drive the real view model
/// without creating a Bluetooth manager or opening a network connection.
@MainActor
protocol PM5BLETransport: AnyObject {
    var onDevicesChange: (([PM5BLECentral.NearbyDevice]) -> Void)? { get set }
    var onStateChange: ((PM5BLECentral.ConnectionState) -> Void)? { get set }
    var onReady: (() -> Void)? { get set }
    var onDisconnect: ((String?) -> Void)? { get set }
    var onBytes: ((Data) -> Void)? { get set }
    func scan()
    func stopScan()
    func connect(to id: UUID)
    /// True when a connection attempt to an already-known peripheral was accepted.
    func connectKnown(_ id: UUID) -> Bool
    func disconnect()
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void)
}

extension PM5BLETransport {
    // Only the real central can reach a peripheral that iOS already knows.
    func connectKnown(_ id: UUID) -> Bool { false }
}

@MainActor
protocol PM5WiFiTransporting: AnyObject {
    var onStateChange: ((PM5WiFiTransport.State) -> Void)? { get set }
    var onReady: (() -> Void)? { get set }
    var onDisconnect: ((String?) -> Void)? { get set }
    var onBytes: ((Data) -> Void)? { get set }
    func connect(to target: PM5NetworkTarget)
    func disconnect(notify: Bool)
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void)
}

extension PM5BLECentral: PM5BLETransport {}
extension PM5WiFiTransport: PM5WiFiTransporting {
    func disconnect(notify: Bool) { disconnect(reason: nil, notify: notify) }
}
