import Foundation

public actor UpdaterService {
    public static let shared = UpdaterService()
    private var running = false

    private init() {}

    public func status(in checkout: UpdaterCheckout) async throws -> BuildStatus {
        try await exclusive { try await readStatus(checkout) }
    }

    public func ports(in checkout: UpdaterCheckout) async throws -> [USBPort] {
        try await exclusive { try await readPorts(checkout) }
    }

    public func device(on port: USBPort, in checkout: UpdaterCheckout) async throws -> DeviceSnapshot {
        try await exclusive {
            guard try await readPorts(checkout).contains(port) else { throw DesktopError.invalidDevice }
            return try await readDevice(port, checkout)
        }
    }

    public func prepare(_ command: UpdaterCommand, in checkout: UpdaterCheckout) async throws -> BuildStatus {
        try await exclusive {
            guard command.arguments == UpdaterCommand.build.arguments || command.arguments == UpdaterCommand.bundledBWM.arguments else {
                throw DesktopError.updaterFailure("This command is not a local build action.")
            }
            _ = try await UpdaterRunner.run(command, in: checkout)
            return try await readStatus(checkout)
        }
    }

    public func preview(on port: USBPort, in checkout: UpdaterCheckout) async throws -> USBApplyPlan {
        try await exclusive { try await readPlan(port, checkout) }
    }

    public func apply(_ reviewed: USBApplyPlan, acknowledgedExclusiveAccess: Bool,
                      in checkout: UpdaterCheckout) async throws -> String {
        try await exclusive {
            guard let command = reviewed.confirm(acknowledgedExclusiveAccess: acknowledgedExclusiveAccess) else {
                throw DesktopError.unsafeTarget
            }
            let current = try await readPlan(reviewed.port, checkout)
            guard reviewed == current else { throw DesktopError.stalePlan }
            let result = try await UpdaterRunner.run(command, in: checkout) {
                try checkout.assertUnchanged()
                _ = try checkout.checkArtifact(reviewed.status.pm5)
                if reviewed.includesBWM { _ = try checkout.checkArtifact(reviewed.status.bwm) }
                let fpgaBytes = try checkout.readArtifact(checkout.fpga, limit: 16 * 1024 * 1024)
                guard BoundedFile.hexDigest(fpgaBytes) == reviewed.fpgaSHA256 else { throw DesktopError.stalePlan }
            }
            return result.output.displayText
        }
    }

    public func export(in checkout: UpdaterCheckout, withBWM: Bool) async throws -> TransferArtifacts {
        try await exclusive {
            let status = try await readStatus(checkout)
            guard status.wirelessEligible, !withBWM || status.bwm.isPrepared else { throw DesktopError.invalidArtifact }
            _ = try await UpdaterRunner.run(.exportOS, in: checkout)
            return try TransferArtifacts.validate(in: checkout, status: status, includeBWM: withBWM)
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

    private func readPorts(_ checkout: UpdaterCheckout) async throws -> [USBPort] {
        let result = try await UpdaterRunner.run(.ports, in: checkout)
        return try USBPort.decodeList(result.stdout)
    }

    private func readDevice(_ port: USBPort, _ checkout: UpdaterCheckout) async throws -> DeviceSnapshot {
        let result = try await UpdaterRunner.run(.device(port), in: checkout)
        guard let device = try? JSONDecoder().decode(DeviceSnapshot.self, from: result.stdout),
              device.port == port, device.noncePingVerified else { throw DesktopError.invalidDevice }
        return device
    }

    private func readPlan(_ port: USBPort, _ checkout: UpdaterCheckout) async throws -> USBApplyPlan {
        let discovered = try await readPorts(checkout)
        guard discovered == [port] else { throw DesktopError.unsafeTarget }
        let device = try await readDevice(port, checkout)
        let status = try await readStatus(checkout)
        guard status.pm5.isPrepared else {
            throw DesktopError.updaterFailure("The PM5 OS is not ready. Check Firmware Builds before generating a preview.")
        }
        let fpgaBytes = try checkout.readArtifact(checkout.fpga, limit: 16 * 1024 * 1024)
        let result = try await UpdaterRunner.run(.preview(port), in: checkout)
        guard let preview = String(data: result.stdout, encoding: .utf8),
              let plan = USBApplyPlan.make(port: port, discovered: discovered, device: device, status: status,
                                           preview: preview, fpgaSHA256: BoundedFile.hexDigest(fpgaBytes)) else {
            throw DesktopError.unsafeTarget
        }
        return plan
    }
}
