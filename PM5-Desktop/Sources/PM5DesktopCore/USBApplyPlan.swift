import Foundation

public struct UpdaterCommand: Sendable {
    public let arguments: [String]
    public let name: String
    public let timeout: TimeInterval
    let keepsOutputTail: Bool
    let isReadOnlyReport: Bool
    let approval: Approval?
    public var isCancellable: Bool { approval == nil }

    struct Approval: Sendable {
        let header: String
        let response: Data
    }

    private init(_ arguments: [String], name: String, timeout: TimeInterval = 20,
                 keepsOutputTail: Bool = false, isReadOnlyReport: Bool = false, approval: Approval? = nil) {
        self.arguments = arguments
        self.name = name
        self.timeout = timeout
        self.keepsOutputTail = keepsOutputTail
        self.isReadOnlyReport = isReadOnlyReport
        self.approval = approval
    }

    public static let status = Self(["status", "--json"], name: "Build status")
    public static let ports = Self(["ports"], name: "USB discovery")
    public static let doctor = Self(["doctor"], name: "Toolchain check", timeout: 30, isReadOnlyReport: true)
    public static let drift = Self(["drift"], name: "Upstream drift check", timeout: 60, isReadOnlyReport: true)
    public static let build = Self(["build-pm5"], name: "PM5 build", timeout: 1_800, keepsOutputTail: true)
    public static let bundledBWM = Self(["bundled-bwm"], name: "Module image selection", timeout: 60)
    public static let fetchReviewed = Self(["fetch", "--reviewed"], name: "Firmware download", timeout: 3_600, keepsOutputTail: true)
    public static let exportOS = Self(["export-os"], name: "Wireless export", timeout: 45)

    public static func device(_ port: USBPort) -> Self {
        Self(["device", "--port", port.rawValue], name: "USB device read")
    }

    public static func verify(_ port: USBPort) -> Self {
        Self(["verify", "--port", port.rawValue], name: "Firmware verification", timeout: 30)
    }

    public static func preview(_ port: USBPort) -> Self {
        Self(["apply", "--port", port.rawValue, "--dry-run"], name: "Staged update preview")
    }

    fileprivate static func apply(_ port: USBPort, header: String) -> Self {
        Self(["apply", "--port", port.rawValue], name: "Staged USB update", timeout: 1_800,
             keepsOutputTail: true, approval: Approval(header: header, response: Data("FLASH\n".utf8)))
    }

    var standardInput: Data? { approval?.response }
}

public struct USBApplyPlan: Equatable, Sendable {
    public let port: USBPort
    public let includesBWM: Bool
    public let preview: String
    public let status: BuildStatus
    public let fpgaSHA256: String?
    /// The FPGA design the updater would install.
    public let fpgaUsercode: String?
    public let runningOS: String?
    let bootrom: String?
    let module: String?
    let capabilities: DeviceSnapshot.Capabilities?
    private let header: String

    /// Why the prepared firmware cannot go onto this PM5 yet, or nil when it can.
    public static func blocker(device: DeviceSnapshot, status: BuildStatus) -> String? {
        guard device.usablePM5 else { return "The connected device didn’t identify itself as a supported PM5." }
        guard status.pm5.isPrepared else { return "The PM5 OS isn’t ready: \(status.pm5.stateTitle.lowercased()). Prepare it on the Firmware page." }
        // The updater writes the OS first and then checks the module itself. Only refuse here
        // when that later step is already known to fail.
        guard status.includesBWM, let version = status.bwm.imageVersion,
              device.capabilities?.hasBWM == true, !device.runsModule(version) else { return nil }
        guard device.bwmVersion?.isEmpty == false else {
            return "The Bluetooth/Wi-Fi module isn’t answering, so it can’t be updated. If this PM5 has no module, "
                + "prepare firmware without it in Terminal: ./update.py build-pm5 --base-only"
        }
        guard let charge = device.battery?.charge else {
            return "The Bluetooth/Wi-Fi module needs an update, but its battery level can’t be read."
        }
        guard charge >= 50 else {
            return "The Bluetooth/Wi-Fi module needs an update, but its battery is at \(charge)%. Charge it to at least 50% first."
        }
        return nil
    }

    public static func make(port: USBPort, discovered: [USBPort], device: DeviceSnapshot,
                            status: BuildStatus, preview: String, fpgaSHA256: String? = nil) throws -> Self {
        guard discovered == [port], device.port == port else { throw DesktopError.unsafeTarget }
        if let reason = blocker(device: device, status: status) { throw DesktopError.blocked(reason) }
        guard let image = status.pm5.image, let digest = status.pm5.sha256,
              let firstDryRun = preview.range(of: "\nDry run: would execute: ") else { throw DesktopError.stalePlan }
        let header = String(preview[..<firstDryRun.lowerBound]) + "\n"
        let summary = "PM5 image: \(image)\nSHA-256: \(digest)\n"
        guard header.hasPrefix(summary) || header.contains("\n" + summary),
              !preview.contains("--unlock-bootloader"), !preview.contains("--allow-low-battery"),
              !preview.contains("--yes"), preview.contains("--port \(port.rawValue) "),
              header.contains("\nFPGA image: ") else { throw DesktopError.stalePlan }
        // Cross-check the stage reported by apply, not just the separate status read.
        let plansBWM = header.contains("\nBWM image: ")
        guard plansBWM == status.includesBWM else { throw DesktopError.stalePlan }
        if plansBWM {
            guard let image = status.bwm.image, let version = status.bwm.imageVersion,
                  header.contains("\nBWM image: \(image) (\(version))\n") else { throw DesktopError.stalePlan }
        } else if !header.contains("\nBWM: skipped (") {
            throw DesktopError.stalePlan
        }
        let usercode = header.firstMatch(of: #/\nFPGA image: [^\n]* \(0x([0-9A-F]{8})\);/#).map { String($0.1) }
        return Self(port: port, includesBWM: plansBWM, preview: preview, status: status, fpgaSHA256: fpgaSHA256,
                    fpgaUsercode: usercode, runningOS: device.osLine, bootrom: device.bootromLine, module: device.bwmVersion,
                    capabilities: device.capabilities, header: header)
    }

    public func confirm(acknowledgedExclusiveAccess: Bool) -> UpdaterCommand? {
        guard acknowledgedExclusiveAccess else { return nil }
        return .apply(port, header: header)
    }
}
