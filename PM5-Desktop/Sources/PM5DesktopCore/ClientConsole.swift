import Foundation
import PM5Wire

public enum ClientConsole {
    public enum Preset: String, CaseIterable, Sendable {
        case identifyNFC = "hf 14a reader --skip"
        case identifyFob = "lf em 410x reader"
        case antennaCheck = "hw tune"
        case deviceStatus = "hw status"
        case versions = "hw version"

        public var title: String {
            switch self {
            case .identifyNFC: return "Identify NFC Tag"
            case .identifyFob: return "Identify Fob"
            case .antennaCheck: return "Antenna Check"
            case .deviceStatus: return "Device Status"
            case .versions: return "Versions"
            }
        }

        public var demoOutput: [String] {
            switch self {
            case .identifyNFC: return ["ISO 14443-A tag detected (identifier hidden)", "ATQA: 00 44", "SAK: 00"]
            case .identifyFob: return ["EM410x fob detected (identifier hidden)"]
            case .antennaCheck: return ["LF antenna: 24.8 V at 125 kHz", "HF antenna: 13.6 V at 13.56 MHz"]
            case .deviceStatus: return ["USB connection ready", "Antenna idle"]
            case .versions: return ["Proxmark client · demo build", "PM5 OS · demo build"]
            }
        }

        fileprivate func diagnosticLine(_ line: String) -> String? {
            if line.contains("-->"), line.hasSuffix(rawValue) { return nil }
            switch self {
            case .identifyNFC:
                if line.contains("UID:") { return "ISO 14443-A tag detected (identifier hidden)" }
                let selectionField = #/\b(?:ATQA|SAK)(?:_T)?: [0-9A-F]{2}(?: [0-9A-F]{2})?(?: \[\d+\])?$/#
                if let metadata = line.firstMatch(of: selectionField) {
                    return String(metadata.0)
                }
                return nil // Keep only the selection metadata, not a tag-supplied response.
            case .identifyFob:
                return line.contains("EM 410x ID ") || line.contains("EM 410x XL ID ")
                    ? "EM410x fob detected (identifier hidden)" : nil
            case .antennaCheck, .deviceStatus, .versions:
                return PM5LogRedactor.sanitize(line)
            }
        }
    }

    public enum Error: LocalizedError {
        case clientNotBuilt, clientChanged

        public var errorDescription: String? {
            switch self {
            case .clientNotBuilt: return "Build the PM5 firmware on the Firmware page to prepare its client."
            case .clientChanged:
                return "The client doesn’t match the recorded build. Use Build Again on the Firmware page."
            }
        }
    }

    public struct Transcript: Sendable {
        public static let maximumLines = 5_000
        public private(set) var lines: [String] = []

        public init() {}

        public mutating func append(_ batch: [String]) {
            let kept = batch.suffix(Self.maximumLines)
            lines.removeFirst(max(0, lines.count + kept.count - Self.maximumLines))
            lines.append(contentsOf: kept)
        }

        public mutating func clear() { lines.removeAll() }
    }

    private static func binary(in checkout: UpdaterCheckout) -> URL {
        checkout.directory.appendingPathComponent("sources/pm5/client/proxmark3")
    }

    private static func recordedDigest(in checkout: UpdaterCheckout) -> String? {
        let record = checkout.directory.appendingPathComponent("state/pm5.json")
        guard let data = try? checkout.readArtifact(record, limit: 65_536),
              let value = try? JSONDecoder().decode(ClientBuildRecord.self, from: data).clientSHA256,
              value.isSHA256 else { return nil }
        return value
    }

    public static func hasBuild(in checkout: UpdaterCheckout) -> Bool {
        FileManager.default.isExecutableFile(atPath: binary(in: checkout).path) && recordedDigest(in: checkout) != nil
    }

    public static func run(_ preset: Preset, port: USBPort, in checkout: UpdaterCheckout,
                           onOutput: @escaping UpdaterOutput) async throws {
        try Task.checkCancellation()
        try checkout.assertUnchanged()
        let binary = binary(in: checkout)
        guard FileManager.default.isExecutableFile(atPath: binary.path),
              let digest = recordedDigest(in: checkout) else {
            throw Error.clientNotBuilt
        }
        guard let bytes = try? checkout.readArtifact(binary, limit: 128 * 1024 * 1024),
              BoundedFile.hexDigest(bytes) == digest else { throw Error.clientChanged }
        let directory = checkout.root.appendingPathComponent("PM5-Client", isDirectory: true)
        guard directory.resolvingSymlinksInPath().path == directory.path else { throw DesktopError.checkoutChanged }

        // Run the bytes that were checked, even if an updater build replaces the original afterwards.
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("PM5-Console-\(UUID().uuidString)")
        let files = FileManager.default
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try files.createDirectory(at: staging, withIntermediateDirectories: false, attributes: permissions)
        defer { try? files.removeItem(at: staging) }
        let executable = staging.appendingPathComponent(binary.lastPathComponent)
        try bytes.write(to: executable, options: .withoutOverwriting)
        try files.setAttributes(permissions, ofItemAtPath: executable.path)
        try checkout.assertUnchanged()
        try Task.checkCancellation()
        let arguments = ["--port", port.rawValue, "--incognito", "-c", preset.rawValue]
        let selection = (preset == .identifyNFC || preset == .identifyFob) ? SelectionOutput() : nil
        let progress = ClientProgress()
        do {
            try await ConsoleProcess.run(executable: executable, arguments: arguments, directory: directory) { lines in
                // The client echoes each command once its port is open, so a failure after that isn't a port problem.
                if lines.contains(where: { $0.contains("--> \(preset.rawValue)") }) { progress.openedPort() }
                let safe = lines.compactMap(preset.diagnosticLine)
                if !safe.isEmpty {
                    selection?.markReported()
                    onOutput(safe)
                }
            }
        } catch DesktopError.updaterFailure where preset == .identifyNFC && selection?.reported != true && progress.didOpenPort {
            // No tag answered: the client's last command returned its "nothing found" status, which is its exit code.
        }
        if selection?.reported == false {
            onOutput([preset == .identifyNFC ? "No ISO 14443-A tag was reported." : "No EM410x fob was reported."])
        }
    }
}

private struct ClientBuildRecord: Decodable {
    let clientSHA256: String
    enum CodingKeys: String, CodingKey { case clientSHA256 = "client_sha256" }
}

private final class ClientProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    var didOpenPort: Bool { lock.withLock { opened } }
    func openedPort() { lock.withLock { opened = true } }
}

private final class SelectionOutput: @unchecked Sendable {
    private let lock = NSLock()
    private var didReport = false
    var reported: Bool { lock.withLock { didReport } }
    func markReported() { lock.withLock { didReport = true } }
}
