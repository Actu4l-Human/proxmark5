import Foundation

public struct UpdaterCommand: Sendable {
    public let arguments: [String]
    public let name: String
    public let timeout: TimeInterval
    let keepsOutputTail: Bool
    let approval: Approval?

    struct Approval: Sendable {
        let header: String
        let response: Data
    }

    private init(_ arguments: [String], name: String, timeout: TimeInterval = 20,
                 keepsOutputTail: Bool = false, approval: Approval? = nil) {
        self.arguments = arguments
        self.name = name
        self.timeout = timeout
        self.keepsOutputTail = keepsOutputTail
        self.approval = approval
    }

    public static let status = Self(["status", "--json"], name: "Build status")
    public static let ports = Self(["ports"], name: "USB discovery")
    public static let build = Self(["build-pm5"], name: "PM5 build", timeout: 1_800, keepsOutputTail: true)
    public static let bundledBWM = Self(["bundled-bwm"], name: "Bundled BWM preparation", timeout: 60)
    public static let exportOS = Self(["export-os"], name: "Wireless export", timeout: 45)

    public static func device(_ port: USBPort) -> Self {
        Self(["device", "--port", port.rawValue], name: "USB device read")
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
    public let runningOS: String?
    let bootrom: String?
    let module: String?
    let capabilities: DeviceSnapshot.Capabilities?
    private let header: String

    public static func make(port: USBPort, discovered: [USBPort], device: DeviceSnapshot,
                            status: BuildStatus, preview: String, fpgaSHA256: String? = nil) -> Self? {
        guard discovered == [port], device.port == port, device.usablePM5, status.pm5.isPrepared,
              let image = status.pm5.image, let digest = status.pm5.sha256,
              let firstDryRun = preview.range(of: "\nDry run: would execute: ") else { return nil }
        let header = String(preview[..<firstDryRun.lowerBound]) + "\n"
        let summary = "PM5 image: \(image)\nSHA-256: \(digest)\n"
        guard header.hasPrefix(summary) || header.contains("\n" + summary),
              !preview.contains("--unlock-bootloader"), !preview.contains("--allow-low-battery"),
              !preview.contains("--yes"), preview.contains("--port \(port.rawValue) "),
              header.contains("\nFPGA image: ") else { return nil }
        // Cross-check the stage reported by apply, not just the separate status read.
        let plansBWM = header.contains("\nBWM image: ")
        guard plansBWM == status.includesBWM else { return nil }
        if plansBWM {
            guard let image = status.bwm.image, let version = status.bwm.imageVersion,
                  header.contains("\nBWM image: \(image) (\(version))\n"),
                  device.capabilities?.hasBWM == true, device.bwmVersion?.isEmpty == false,
                  let charge = device.battery?.charge, charge >= 50 else { return nil }
        } else if !header.contains("\nBWM: skipped (") {
            return nil
        }
        return Self(port: port, includesBWM: plansBWM, preview: preview, status: status, fpgaSHA256: fpgaSHA256,
                    runningOS: device.osLine, bootrom: device.bootromLine, module: device.bwmVersion,
                    capabilities: device.capabilities, header: header)
    }

    public func confirm(acknowledgedExclusiveAccess: Bool) -> UpdaterCommand? {
        guard acknowledgedExclusiveAccess else { return nil }
        return .apply(port, header: header)
    }
}
