import Foundation
import PM5Wire

public enum DesktopError: LocalizedError {
    case invalidCheckout, checkoutChanged, invalidPorts, invalidDevice, invalidMemory
    case invalidArtifact, stalePlan, unsafeTarget, outputLimit, invalidStatus
    case blocked(String), updaterFailure(String), timedOut(String), cancelled(String)

    public var errorDescription: String? {
        switch self {
        case .invalidCheckout:
            return "Choose the main folder of your PM5 project on this Mac. It must contain PM5-Updates with update.py, pm5usb.py and upstream.json."
        case .checkoutChanged: return "The updater files changed since you trusted this folder. Choose and trust the folder again."
        case .invalidPorts: return "The updater returned an unrecognized USB port list. No port was opened."
        case .invalidDevice: return "The connected device didn’t answer as a PM5. Reconnect it and check again."
        case .invalidMemory: return "Choose an intact PM5 Companion JSON memory export (up to 1 MiB of memory data)."
        case .invalidArtifact: return "A firmware file doesn’t match the prepared build. Prepare the firmware again."
        case .stalePlan: return "The PM5 or the prepared firmware changed after you reviewed the update. Nothing was written. Check for an update again."
        case .unsafeTarget: return "Connect exactly one PM5 over USB, then check again."
        case .outputLimit: return "The updater printed more than the app can process."
        case .invalidStatus: return "The updater’s firmware status couldn’t be read. Make sure this folder is an up-to-date PM5 project."
        case .blocked(let reason), .updaterFailure(let reason): return reason
        case .cancelled(let name): return "\(name) was cancelled."
        case .timedOut(let name): return "\(name) timed out. The updater was stopped. If this occurred during an update, check the device over USB before retrying."
        }
    }
}

extension String {
    /// "900 · c1dc5df9e" for "Iceman/master/v4.21611-900-gc1dc5df9e-suspect 2026-12-20 …".
    public var firmwareVersion: String {
        guard let match = firstMatch(of: #/-(\d+)-g([0-9a-f]{7,12})/#) else {
            return split(whereSeparator: \.isWhitespace).first.map(String.init) ?? self
        }
        return "\(match.1) · \(match.2)"
    }

    /// True when both lines name the same release series and this one has fewer commits.
    func isOlderFirmware(than other: String) -> Bool {
        func series(_ line: String) -> (String, Int)? {
            line.firstMatch(of: #/(v[\w.]+)-(\d+)-g[0-9a-f]{7,12}/#).flatMap { match in Int(match.2).map { (String(match.1), $0) } }
        }
        guard let mine = series(self), let theirs = series(other) else { return false }
        return mine.0 == theirs.0 ? mine.1 < theirs.1 : mine.0.compare(theirs.0, options: .numeric) == .orderedAscending
    }

    var isSHA256: Bool {
        utf8.count == 64 && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public var displayText: String {
        replacingOccurrences(of: #"\x1B\[[0-?]*[ -/]*[@-~]"#, with: "", options: .regularExpression)
            .unicodeScalars.reduce(into: "") { result, scalar in
                if scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar) {
                    result.unicodeScalars.append(scalar)
                }
            }
    }
}

public struct USBPort: RawRepresentable, Hashable, Codable, Sendable {
    public let rawValue: String

    public init?(rawValue: String) {
        guard ["/dev/cu.usbmodem", "/dev/tty.usbmodem"].contains(where: { prefix in
            guard rawValue.hasPrefix(prefix) else { return false }
            let suffix = rawValue.utf8.dropFirst(prefix.utf8.count)
            return (1...96).contains(suffix.count) && suffix.allSatisfy {
                (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || [45, 46, 95].contains($0)
            }
        }) else { return nil }
        self.rawValue = rawValue
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        guard let port = Self(rawValue: value) else { throw DesktopError.invalidPorts }
        self = port
    }

    public static func decodeList(_ data: Data) throws -> [Self] {
        guard let text = String(data: data, encoding: .utf8) else { throw DesktopError.invalidPorts }
        let lines = text.split(whereSeparator: \.isNewline)
        if lines == ["No Proxmark USB serial ports detected."] { return [] }
        guard !lines.isEmpty, lines.count <= 64 else { throw DesktopError.invalidPorts }
        let ports = try lines.map { line in
            guard let port = Self(rawValue: String(line)) else { throw DesktopError.invalidPorts }
            return port
        }
        return Set(ports).sorted { $0.rawValue < $1.rawValue }
    }
}

public struct BuildStatus: Decodable, Equatable, Sendable {
    public struct Image: Decodable, Equatable, Sendable {
        public let state: String
        public let sourceCommit: String?
        public let recordedCommit: String?
        public let image: String?
        public let origin: String?
        public let sha256: String?
        public let osLine: String?
        public let bwmEnabled: Bool?
        public let appReviewed: Bool?
        public let method: String?
        public let imageVersion: String?

        enum CodingKeys: String, CodingKey {
            case state, image, origin, sha256, method
            case sourceCommit = "source_commit", recordedCommit = "recorded_commit", osLine = "os_line"
            case bwmEnabled = "bwm_enabled", appReviewed = "app_reviewed", imageVersion = "image_version"
        }

        public var isPrepared: Bool {
            state == "ready" && image?.hasPrefix("/") == true && sha256?.isSHA256 == true
                && sourceCommit != nil && recordedCommit == sourceCommit
        }

        public var stateTitle: String {
            switch state {
            case "ready": return isPrepared ? "Ready" : "Incomplete record"
            case "not-fetched": return "Not downloaded"
            case "not-prepared": return "Not prepared"
            case "dirty-source": return "Source files were edited"
            case "stale-source": return "Sources changed since it was prepared"
            case "image-missing": return "Image missing"
            case "image-changed": return "Image changed since it was prepared"
            default: return "Unknown status"
            }
        }

        public var needsDownload: Bool { state == "not-fetched" }
        /// The updater refuses to touch a source folder with local edits, so preparing again cannot help.
        public var hasLocalEdits: Bool { state == "dirty-source" }
    }

    public let pm5: Image
    public let bwm: Image
    public var includesBWM: Bool {
        pm5.isPrepared && pm5.bwmEnabled == true && bwm.isPrepared && bwm.imageVersion?.isEmpty == false
    }

    public var wirelessEligible: Bool {
        guard pm5.isPrepared, pm5.bwmEnabled == true, pm5.appReviewed == true,
              let label = pm5.osLine?.split(whereSeparator: \.isWhitespace).first else { return false }
        return !label.localizedCaseInsensitiveContains("dirty") && !label.localizedCaseInsensitiveContains("unclean")
    }
}

public struct DeviceSnapshot: Decodable, Sendable {
    public struct Capabilities: Decodable, Equatable, Sendable {
        public let isPM5: Bool
        public let hasBWM: Bool
        public let hasHFA: Bool
        public let hasISO15693: Bool
        public let hasLF: Bool
        public let maximumPayload: Int

        enum CodingKeys: String, CodingKey {
            case isPM5 = "is_pm5", hasBWM = "has_bwm", hasHFA = "has_hf_a", hasISO15693 = "has_iso15693"
            case hasLF = "has_lf", maximumPayload = "maximum_payload"
        }
    }

    public struct Battery: Decodable, Sendable {
        public let present: Bool
        public let gaugeOK: Bool
        public let chargePercent: Int
        public let voltageMV: Int
        public let currentMA: Int
        public let temperatureC: Double
        public let chargeStatus: Int
        public let healthPercent: Int

        enum CodingKeys: String, CodingKey {
            case present, gaugeOK = "gauge_ok", chargePercent = "charge_percent", voltageMV = "voltage_mv"
            case currentMA = "current_ma", temperatureC = "temperature_c", chargeStatus = "charge_status", healthPercent = "health_percent"
        }

        public var charge: Int? { present && gaugeOK && (0...100).contains(chargePercent) ? chargePercent : nil }
        public var charging: Bool { chargeStatus == 1 || chargeStatus == 2 }
    }

    public let port: USBPort
    public let noncePingVerified: Bool
    public let osLine: String?
    public let bootromLine: String?
    public let capabilitiesVersion: Int?
    public let capabilities: Capabilities?
    public let battery: Battery?
    public let bwmVersion: String?
    // Can contain a serial number. Only the FPGA usercode is ever read from it.
    private let versionText: String?

    enum CodingKeys: String, CodingKey {
        case versionText = "version_text"
        case port, battery, noncePingVerified = "nonce_ping_verified", osLine = "os_line", bootromLine = "bootrom_line"
        case capabilitiesVersion = "capabilities_version", capabilities = "capabilities_v13", bwmVersion = "bwm_version"
    }

    public var usablePM5: Bool { noncePingVerified && capabilitiesVersion == 13 && capabilities?.isPM5 == true }

    /// Identifies the running FPGA design, as update.py reads it from the version banner.
    public var fpgaUsercode: String? {
        versionText?.firstMatch(of: #/(?m)^[ \t]*Usercode\.\.\.[ \t]+0x([0-9A-Fa-f]{8})\s*$/#).map { $0.1.uppercased() }
    }

    /// Same rule as update.py: the module may report only the hash at the end of the image version.
    public func runsModule(_ imageVersion: String) -> Bool {
        guard let running = bwmVersion, !running.isEmpty else { return false }
        return running == imageVersion || (imageVersion.count > running.count + 2 && imageVersion.hasSuffix("-g" + running))
    }

    /// Why the iPhone app could not install an OS on this PM5, or nil when it could.
    public var wirelessUpdateBlocker: String? {
        guard capabilities?.hasBWM == true else {
            return "The running OS has no Bluetooth or Wi-Fi support, so the iPhone app can’t reach this PM5."
        }
        guard let bootromLine, PM5Capabilities.allowsWirelessFlash(bootrom: bootromLine) else {
            return "This PM5’s bootrom (\(bootromLine?.firmwareVersion ?? "not reported")) isn’t on the iPhone app’s list for wireless OS updates. "
                + "Update over USB here, or update the bootrom first with ./update.py flash-bootrom in Terminal."
        }
        return nil
    }

    public var redactedReport: String {
        let osRevision = Self.revision(osLine) ?? "not reported"
        let bootrom = Self.revision(bootromLine) ?? "not reported"
        let bwm = bwmVersion.flatMap { version in
            version.range(of: #"\AV[0-9]{1,6}(?:-[0-9]{1,6}-g[0-9a-f]{7,12})?\z"#, options: .regularExpression) != nil
                ? version : nil
        } ?? "not reported"
        let charge = battery?.charge.map { "\($0)%" } ?? "unavailable"
        let hardware = usablePM5 ? "PM5 (capabilities v13)" : "Unconfirmed"
        let module = capabilities.map { $0.hasBWM ? "reported by OS" : "not reported by OS" } ?? "unknown"
        return """
        PM5 Desktop · Redacted device report
        Hardware: \(hardware)
        USB nonce ping: \(noncePingVerified ? "verified" : "unverified")
        OS revision: \(osRevision)
        Bootrom revision: \(bootrom)
        BWM support: \(module)
        BWM version: \(bwm)
        Battery charge: \(charge)
        """ + "\n"
    }

    private static func revision(_ line: String?) -> String? {
        guard let label = line?.split(whereSeparator: \.isWhitespace).first,
              let range = label.range(of: #"-g[0-9a-f]{7,12}(?=-(?:suspect|unclean)$|$)"#, options: .regularExpression) else { return nil }
        return String(label[range].dropFirst(2))
    }
}
