import Darwin
import Foundation
import PM5Wire

@MainActor
public protocol PM5USBTransport: AnyObject {
    var onBytes: ((Data) -> Void)? { get set }
    /// Called once if the connection ends for any reason other than `close()`.
    var onDisconnect: ((String) -> Void)? { get set }
    func open() throws
    func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void)
    func close()
}

/// A PM5 USB serial port, held exclusively while it is open so the updater and other
/// Proxmark programs cannot use the PM5 at the same time.
@MainActor
public final class USBSerialTransport: PM5USBTransport {
    enum PortError: LocalizedError {
        case inUse, unavailable(String), disconnected, writeTimedOut
        var errorDescription: String? {
            switch self {
            case .inUse: return "Another program is using this PM5. Close it and try again."
            case .unavailable(let reason): return "The PM5’s USB port couldn’t be opened (\(reason))."
            case .disconnected: return "The PM5 was disconnected."
            case .writeTimedOut: return "The PM5 stopped accepting commands over USB."
            }
        }
    }

    public var onBytes: ((Data) -> Void)?
    public var onDisconnect: ((String) -> Void)?
    private let path: String
    private var port: SerialPort?

    public init(path: String) { self.path = path }

    public func open() throws {
        guard port == nil else { return }
        let port = try SerialPort(path: path)
        self.port = port
        port.start { [weak self, weak port] event in
            // The main queue keeps chunks in order; a Task per chunk would not promise that.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let port, self.port === port else { return }
                    switch event {
                    case .bytes(let data): self.onBytes?(data)
                    case .ended: self.end(PortError.disconnected)
                    }
                }
            }
        }
    }

    public func send(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        guard let port else { completion(.failure(PM5PreWriteFailure(PortError.disconnected))); return }
        port.write(data) { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let error else { completion(.success(())); return }
                    // A failed write may have sent part of a frame, so the stream cannot be reused.
                    if let self, self.port === port { self.end(error) }
                    completion(.failure(error))
                }
            }
        }
    }

    public func close() {
        port?.stop()
        port = nil
    }

    private func end(_ reason: Error) {
        close()
        onDisconnect?(reason.localizedDescription)
    }
}

/// Owns the descriptor. All I/O happens on its serial queue.
private final class SerialPort: @unchecked Sendable {
    enum Event { case bytes(Data), ended }

    private let descriptor: Int32
    private let queue = DispatchQueue(label: "org.pm5.desktop.usb")
    private let source: DispatchSourceRead

    init(path: String) throws {
        typealias PortError = USBSerialTransport.PortError
        let descriptor = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            throw errno == EBUSY ? PortError.inUse : PortError.unavailable(String(cString: strerror(errno)))
        }
        // The official client takes this lock; TIOCEXCL keeps later programs, including update.py, out.
        var lock = flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        var settings = termios()
        let failure: PortError?
        if fcntl(descriptor, F_SETLK, &lock) == -1 { failure = .inUse }
        else if ioctl(descriptor, TIOCEXCL) == -1 || tcgetattr(descriptor, &settings) == -1 {
            failure = .unavailable(String(cString: strerror(errno)))
        } else {
            cfmakeraw(&settings)
            failure = tcsetattr(descriptor, TCSANOW, &settings) == 0 ? nil : .unavailable(String(cString: strerror(errno)))
        }
        if let failure {
            Darwin.close(descriptor)
            throw failure
        }
        self.descriptor = descriptor
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
    }

    func start(_ handler: @escaping @Sendable (Event) -> Void) {
        let descriptor = descriptor
        source.setEventHandler { [weak source] in
            var buffer = [UInt8](repeating: 0, count: 8_192)
            let count = Darwin.read(descriptor, &buffer, buffer.count)
            if count > 0 { handler(.bytes(Data(buffer.prefix(count)))) }
            else if count == 0 || (errno != EAGAIN && errno != EINTR) {
                source?.cancel()
                handler(.ended)
            }
        }
        source.setCancelHandler { Darwin.close(descriptor) }
        source.resume()
    }

    func write(_ data: Data, completion: @escaping @Sendable (Error?) -> Void) {
        queue.async { [descriptor, source] in
            // Cancelling closes the descriptor, and its number may already belong to another file.
            guard !source.isCancelled else { return completion(USBSerialTransport.PortError.disconnected) }
            var pending = data[...]
            let deadline = DispatchTime.now() + 5
            while !pending.isEmpty {
                let count = pending.withUnsafeBytes { Darwin.write(descriptor, $0.baseAddress, $0.count) }
                if count > 0 { pending = pending.dropFirst(count); continue }
                guard errno == EAGAIN || errno == EINTR else { return completion(USBSerialTransport.PortError.disconnected) }
                guard DispatchTime.now() < deadline else { return completion(USBSerialTransport.PortError.writeTimedOut) }
                var ready = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
                _ = poll(&ready, 1, 100)
            }
            completion(nil)
        }
    }

    /// Runs after any queued write, so a final field-off frame is not cut short.
    func stop() {
        queue.async { self.source.cancel() }
    }
}
