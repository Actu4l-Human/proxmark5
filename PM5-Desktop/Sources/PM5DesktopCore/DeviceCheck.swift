import Foundation

/// The connected PM5 next to the firmware prepared for it.
public struct DeviceCheck: Sendable {
    public struct Part: Identifiable, Equatable, Sendable {
        public enum Result: String, Sendable {
            case current = "Current"
            case update = "Will update"
            case rebuild = "Different build"
            case older = "Older than running"
            case ifDifferent = "If different"
            case afterOS = "Checked after the OS"
            case notPrepared = "Not prepared"
            case neverWritten = "Never written here"
        }
        public let name: String
        public let running: String?
        public let prepared: String?
        public let result: Result
        public var id: String { name }
    }

    public let device: DeviceSnapshot
    public let status: BuildStatus
    public let plan: USBApplyPlan?
    public let blocker: String?
    public let date: Date

    public init(device: DeviceSnapshot, status: BuildStatus, plan: USBApplyPlan?, blocker: String?, date: Date = Date()) {
        self.device = device
        self.status = status
        self.plan = plan
        self.blocker = blocker
        self.date = date
    }

    /// Everything the updater would write is already running.
    public var isCurrent: Bool { plan != nil && parts.allSatisfy { [.current, .notPrepared, .neverWritten].contains($0.result) } }
    public var wouldDowngrade: Bool { parts.contains { $0.result == .older } }

    public var parts: [Part] { [os, fpga, module, bootrom] }

    private var os: Part {
        let prepared = status.pm5.isPrepared ? status.pm5.osLine : nil
        let result: Part.Result
        if let prepared {
            if prepared == device.osLine { result = .current }
            else if prepared.firmwareVersion == device.osLine?.firmwareVersion { result = .rebuild }
            else if let running = device.osLine, prepared.isOlderFirmware(than: running) { result = .older }
            else { result = .update }
        } else { result = .notPrepared }
        return Part(name: "PM5 OS", running: device.osLine?.firmwareVersion, prepared: prepared?.firmwareVersion, result: result)
    }

    private var fpga: Part {
        let running = device.fpgaUsercode, prepared = plan?.fpgaUsercode
        let result: Part.Result = prepared == nil ? .notPrepared : running == nil ? .ifDifferent : running == prepared ? .current : .update
        return Part(name: "FPGA", running: running, prepared: prepared, result: result)
    }

    private var module: Part {
        let prepared = status.includesBWM ? status.bwm.imageVersion : nil
        let result: Part.Result
        if let prepared {
            if device.capabilities?.hasBWM != true { result = .afterOS }
            else { result = device.runsModule(prepared) ? .current : .update }
        } else { result = .notPrepared }
        return Part(name: "Bluetooth/Wi-Fi module", running: device.bwmVersion, prepared: prepared, result: result)
    }

    private var bootrom: Part {
        Part(name: "Bootrom", running: device.bootromLine?.firmwareVersion, prepared: nil, result: .neverWritten)
    }
}

/// Follows `update.py apply` through the milestones it prints.
public struct UpdateProgress: Equatable, Sendable {
    public enum Step: String, CaseIterable, Identifiable, Sendable {
        case writeOS = "Write OS", checkOS = "Check OS", fpga = "FPGA", module = "Write module", checkModule = "Check module"
        public var id: Self { self }
    }
    public enum State: Sendable { case pending, active, done, skipped }

    public let steps: [Step]
    public private(set) var active: Step? = .writeOS
    private var skipped: Set<Step> = []

    public init(includesModule: Bool) {
        steps = includesModule ? Step.allCases : [.writeOS, .checkOS, .fpga]
    }

    public func state(of step: Step) -> State {
        if skipped.contains(step) { return .skipped }
        guard let active else { return .done }
        let order = Step.allCases
        guard let position = order.firstIndex(of: step), let current = order.firstIndex(of: active) else { return .pending }
        return position < current ? .done : position == current ? .active : .pending
    }

    public mutating func read(_ line: String) {
        if line.hasPrefix("PASS ping:"), active == .writeOS { active = .checkOS }
        else if line.hasPrefix("PASS pm5-os:"), active == .checkOS { active = .fpga }
        else if line.hasPrefix("PASS FPGA usercode:") { active = steps.contains(.module) ? .module : nil }
        else if line.hasPrefix("BWM already runs") { skipped = [.module, .checkModule]; active = nil }
        else if line.hasPrefix("PASS ping:"), active == .module { active = .checkModule }
        else if line.hasPrefix("PASS bwm-version:"), active == .checkModule { active = nil }
    }
}

/// One line of `update.py verify`.
public struct VerificationCheck: Identifiable, Equatable, Sendable {
    public enum State: String, Sendable { case pass = "PASS", fail = "FAIL", skip = "SKIP", info = "INFO" }
    public let state: State
    public let name: String
    public let detail: String
    public var id: String { name }

    init?(line: String) {
        guard let match = line.wholeMatch(of: #/(PASS|FAIL|SKIP|INFO) ([^:]+): (.*)/#),
              let state = State(rawValue: String(match.1)) else { return nil }
        let names = ["ping": "Connection", "pm5-os": "PM5 OS", "capabilities": "Features", "bwm-version": "Bluetooth/Wi-Fi module",
                     "bootrom": "Bootrom", "battery": "Battery", "app-bwm-update": "Module updates from iPhone"]
        self.state = state
        name = names[String(match.2)] ?? String(match.2)
        detail = String(match.3)
    }
}
