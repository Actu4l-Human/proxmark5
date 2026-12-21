import Foundation

struct PM5DeviceHealth: Equatable {
    enum CapabilitiesCheck: Equatable {
        case matches(version: UInt8)
        case changed
        case unavailable
    }

    let roundTripMilliseconds: Double
    let capabilitiesCheck: CapabilitiesCheck
    let finishedAt: Date
    let completed: Bool

    static let reconnectMessage = "Capabilities changed or could not be validated. Reconnect before device operations."
}

struct PM5DeviceFirmware {
    static let comparisonRevision = "c1dc5df9e"
    static let bundledFPGAUsercode: UInt32 = 0x0000817E
    static let bundledBWMVersion = "V10"

    enum Review: Equatable { case listed, notListed, unreported }
    enum Comparison: Equatable { case matches, differs, unreported }

    let osVersion: String?
    let bootrom: String?
    let fpgaUsercode: UInt32?
    let bwmVersion: String?
    let osReview: Review
    let bootromReview: Review

    init(versionText: String, bwmVersion: String?) {
        osVersion = Self.reportedValue("OS", in: versionText)
        bootrom = Self.reportedValue("Bootrom", in: versionText)
        let code = Self.reportedValue("Usercode", in: versionText)
        if let code, code.range(of: #"\A0[xX][0-9a-fA-F]{8}\z"#, options: .regularExpression) != nil {
            fpgaUsercode = UInt32(code.dropFirst(2), radix: 16)
        } else {
            fpgaUsercode = nil
        }
        self.bwmVersion = bwmVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        osReview = osVersion == nil ? .unreported : PM5Capabilities.reportsReviewedOS(versionText) ? .listed : .notListed
        bootromReview = bootrom == nil ? .unreported
            : PM5Capabilities.reportsWirelessFlashBootrom(versionText) ? .listed : .notListed
    }

    var fpgaComparison: Comparison { Self.compare(fpgaUsercode, with: Self.bundledFPGAUsercode) }
    var bwmComparison: Comparison { Self.compare(bwmVersion, with: Self.bundledBWMVersion) }

    private static func compare<T: Equatable>(_ value: T?, with reference: T) -> Comparison {
        guard let value else { return .unreported }
        return value == reference ? .matches : .differs
    }

    private static func reportedValue(_ name: String, in text: String) -> String? {
        guard let line = PM5Capabilities.line(name, in: text) else { return nil }
        let content = line.trimmingCharacters(in: .whitespaces).dropFirst(name.count).drop(while: { $0 == "." })
        let value = String(content).trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : value
    }
}

@MainActor
extension PM5ViewModel {
    var canRefreshDeviceHealth: Bool {
        isConnected && isResponsive && capabilities != nil && !isBusy && radioMode == .none &&
            isRecoveryReady && recoveryError == nil && !requiresRecoveryValidation &&
            !isLifecycleTransitioning && !isRecoveryWorkflowBusy && !dashboard.requiresReconnect
    }

    func refreshDeviceHealth() {
        guard canRefreshDeviceHealth, let activeCapabilities = capabilities else { return }
        run("Checking device health") {
            let epoch = self.connectionEpoch
            self.dashboard.beginHealthCheck()

            let clock = ContinuousClock()
            let sentAt = clock.now
            let ping = try await self.request(PM5Wire.Command.ping, label: "Health ping", timeout: 5)
            let latency = sentAt.duration(to: clock.now).components
            let milliseconds = Double(latency.seconds) * 1_000 + Double(latency.attoseconds) / 1e15
            try self.ensureSuccess(ping, context: "Health ping")

            var check: PM5DeviceHealth.CapabilitiesCheck = .unavailable
            var completed = false
            defer {
                if self.connectionEpoch == epoch && self.isConnected && !Task.isCancelled {
                    self.dashboard.finishHealthCheck(PM5DeviceHealth(roundTripMilliseconds: milliseconds,
                        capabilitiesCheck: check, finishedAt: Date(), completed: completed))
                }
            }

            let reply = try await self.request(PM5Command.capabilities, label: "Health capabilities", timeout: 5)
            guard let liveCapabilities = try? PM5Capabilities(reply: reply) else {
                throw PM5FeatureError.invalidResponse(PM5DeviceHealth.reconnectMessage)
            }
            guard liveCapabilities == activeCapabilities else {
                check = .changed
                throw PM5FeatureError.invalidResponse(PM5DeviceHealth.reconnectMessage)
            }
            check = .matches(version: liveCapabilities.version)
            try await self.getVersion()
            if liveCapabilities.supports(PM5Command.battery) { try await self.getBattery() }
            if liveCapabilities.supports(PM5BWMFirmware.command) { _ = try await self.refreshRunningBWMVersion() }
            completed = true
        }
    }
}
