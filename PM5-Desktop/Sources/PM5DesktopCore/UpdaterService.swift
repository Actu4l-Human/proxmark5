import Foundation

public actor UpdaterService {
    public static let shared = UpdaterService()
    private var running = false

    private init() {}

    public func status(in checkout: UpdaterCheckout) async throws -> BuildStatus {
        try await exclusive { try await readStatus(checkout) }
    }

    /// Compares the only connected PM5 with the prepared firmware. Nothing is written.
    public func check(in checkout: UpdaterCheckout) async throws -> DeviceCheck {
        try await exclusive { try await inspect(checkout) }
    }

    /// A mismatch is a result, not an error: the updater exits nonzero after printing its findings.
    public func verify(in checkout: UpdaterCheckout) async throws -> [VerificationCheck] {
        try await exclusive {
            let port = try await onlyPort(checkout)
            let lines = LineCollector()
            do { _ = try await UpdaterRunner.run(.verify(port), in: checkout, onOutput: { lines.append($0) }) }
            catch DesktopError.updaterFailure where lines.checks.contains(where: { $0.state == .fail }) {}
            guard !lines.checks.isEmpty else { throw DesktopError.invalidDevice }
            return lines.checks
        }
    }

    public func report(_ command: UpdaterCommand, in checkout: UpdaterCheckout) async throws -> String {
        try await exclusive {
            guard command.isReadOnlyReport else {
                throw DesktopError.updaterFailure("This command is not a read-only report.")
            }
            let result = try await UpdaterRunner.run(command, in: checkout)
            return result.output.displayText
        }
    }

    public func prepare(_ command: UpdaterCommand, in checkout: UpdaterCheckout, onOutput: UpdaterOutput? = nil) async throws {
        try await exclusive {
            guard [UpdaterCommand.fetchReviewed, .build, .bundledBWM].contains(where: { $0.arguments == command.arguments }) else {
                throw DesktopError.updaterFailure("This command doesn’t prepare firmware.")
            }
            _ = try await UpdaterRunner.run(command, in: checkout, onOutput: onOutput)
        }
    }

    public func apply(_ reviewed: USBApplyPlan, acknowledgedExclusiveAccess: Bool,
                      in checkout: UpdaterCheckout, onOutput: UpdaterOutput? = nil) async throws {
        try await exclusive {
            guard let command = reviewed.confirm(acknowledgedExclusiveAccess: acknowledgedExclusiveAccess) else {
                throw DesktopError.unsafeTarget
            }
            let current = try await inspect(checkout)
            if let blocker = current.blocker { throw DesktopError.blocked(blocker) }
            guard reviewed == current.plan else { throw DesktopError.stalePlan }
            _ = try await UpdaterRunner.run(command, in: checkout, onOutput: onOutput) {
                try checkout.assertUnchanged()
                _ = try checkout.checkArtifact(reviewed.status.pm5)
                if reviewed.includesBWM { _ = try checkout.checkArtifact(reviewed.status.bwm) }
                let fpgaBytes = try checkout.readArtifact(checkout.fpga, limit: 16 * 1024 * 1024)
                guard BoundedFile.hexDigest(fpgaBytes) == reviewed.fpgaSHA256 else { throw DesktopError.stalePlan }
            }
        }
    }

    public func export(in checkout: UpdaterCheckout, withBWM: Bool) async throws -> TransferArtifacts {
        try await exclusive {
            let status = try await readStatus(checkout)
            guard status.wirelessEligible, !withBWM || status.bwm.isPrepared else { throw DesktopError.invalidArtifact }
            _ = try await UpdaterRunner.run(.exportOS, in: checkout)
            return try TransferArtifacts.stage(in: checkout, status: status, includeBWM: withBWM)
        }
    }

    private func exclusive<T>(_ operation: () async throws -> T) async throws -> T {
        guard !running else { throw DesktopError.updaterFailure("The updater is already in use. Wait for it to finish.") }
        running = true
        defer { running = false }
        return try await operation()
    }

    private func readStatus(_ checkout: UpdaterCheckout) async throws -> BuildStatus {
        let result = try await UpdaterRunner.run(.status, in: checkout)
        guard let status = try? JSONDecoder().decode(BuildStatus.self, from: result.stdout) else { throw DesktopError.invalidStatus }
        return status
    }

    private func onlyPort(_ checkout: UpdaterCheckout) async throws -> USBPort {
        let result = try await UpdaterRunner.run(.ports, in: checkout)
        let ports = try USBPort.decodeList(result.stdout)
        guard let port = ports.first, ports.count == 1 else { throw DesktopError.unsafeTarget }
        return port
    }

    private func readDevice(_ port: USBPort, _ checkout: UpdaterCheckout) async throws -> DeviceSnapshot {
        let result = try await UpdaterRunner.run(.device(port), in: checkout)
        guard let device = try? JSONDecoder().decode(DeviceSnapshot.self, from: result.stdout),
              device.port == port, device.noncePingVerified else { throw DesktopError.invalidDevice }
        return device
    }

    private func inspect(_ checkout: UpdaterCheckout) async throws -> DeviceCheck {
        let port = try await onlyPort(checkout)
        let device = try await readDevice(port, checkout)
        let status = try await readStatus(checkout)
        if let blocker = USBApplyPlan.blocker(device: device, status: status) {
            return DeviceCheck(device: device, status: status, plan: nil, blocker: blocker)
        }
        let fpgaBytes = try checkout.readArtifact(checkout.fpga, limit: 16 * 1024 * 1024)
        let result = try await UpdaterRunner.run(.preview(port), in: checkout)
        guard let preview = String(data: result.stdout, encoding: .utf8) else { throw DesktopError.stalePlan }
        let plan = try USBApplyPlan.make(port: port, discovered: [port], device: device, status: status,
                                         preview: preview, fpgaSHA256: BoundedFile.hexDigest(fpgaBytes))
        return DeviceCheck(device: device, status: status, plan: plan, blocker: nil)
    }
}

/// Output arrives on the runner's serial queue and is read after the runner has finished.
private final class LineCollector: @unchecked Sendable {
    private(set) var checks: [VerificationCheck] = []
    func append(_ lines: [String]) { checks += lines.compactMap(VerificationCheck.init) }
}
