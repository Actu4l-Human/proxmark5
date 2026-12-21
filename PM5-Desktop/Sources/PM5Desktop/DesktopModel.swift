import AppKit
import Foundation
import Observation
import PM5DesktopCore

@MainActor @Observable final class DesktopModel {
    enum Page: String, CaseIterable, Identifiable {
        case device = "USB device", builds = "Firmware builds", transfer = "Send to iPhone", memory = "Memory compare"
        var id: Self { self }
        var icon: String {
            switch self {
            case .device: return "cable.connector"
            case .builds: return "shippingbox"
            case .transfer: return "iphone.and.arrow.right.outward"
            case .memory: return "doc.on.doc"
            }
        }
    }

    enum MemorySlot: String, Identifiable {
        case reference, candidate
        var id: Self { self }
    }

    let demo: Bool
    var page: Page = .device
    var candidate: UpdaterCheckout?
    private(set) var checkout: UpdaterCheckout?
    private(set) var busy: String?
    private(set) var status: BuildStatus?
    private(set) var ports: [USBPort]?
    var port: USBPort? { didSet { if oldValue != port { device = nil; plan = nil } } }
    private(set) var device: DeviceSnapshot?
    private(set) var plan: USBApplyPlan?
    var includeBWM = false { didSet { if oldValue != includeBWM { transfer = nil } } }
    private(set) var transfer: TransferArtifacts?
    private var reference: MemoryFile?
    private var candidateMemory: MemoryFile?
    private(set) var difference: MemoryFile.Difference?
    private(set) var notice: String?
    var error: String?

    init(demo: Bool) {
        self.demo = demo
        if demo {
            status = try? DesktopFixtures.status()
            let sample = try? DesktopFixtures.device()
            ports = sample.map { [$0.port] }
            port = sample?.port
            device = sample
            if let sample, let status = self.status, let preview = try? DesktopFixtures.preview() {
                plan = USBApplyPlan.make(port: sample.port, discovered: [sample.port], device: sample, status: status,
                                         preview: preview, fpgaSHA256: String(repeating: "c", count: 64))
            }
            reference = try? DesktopFixtures.memory("memory-a")
            candidateMemory = try? DesktopFixtures.memory("memory-b")
            if let reference, let candidateMemory { difference = reference.compare(to: candidateMemory) }
        }
    }

    var canUseUpdater: Bool { checkout != nil && busy == nil && !demo }

    func selectCheckout(_ url: URL) {
        guard busy == nil, !demo else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do { candidate = try UpdaterCheckout.validate(url) } catch { self.error = error.localizedDescription }
    }

    func approveCheckout() {
        guard busy == nil, let candidate else { return }
        self.candidate = nil
        checkout = candidate
        status = nil
        ports = nil
        port = nil
        device = nil
        plan = nil
        includeBWM = false
        transfer = nil
        notice = nil
    }

    func refreshStatus() {
        run("Reading prepared builds…") { checkout in
            self.status = nil
            self.plan = nil
            self.transfer = nil
            self.status = try await UpdaterService.shared.status(in: checkout)
        }
    }

    func refreshPorts() {
        run("Finding USB ports…") { checkout in
            let selection = self.port
            self.ports = nil
            self.port = nil
            self.device = nil
            self.plan = nil
            let discovered = try await UpdaterService.shared.ports(in: checkout)
            self.ports = discovered
            if discovered.count == 1 { self.port = discovered.first }
            else if let selection, discovered.contains(selection) { self.port = selection }
        }
    }

    func readDevice() {
        guard let port else { return }
        run("Reading device telemetry…") { checkout in
            self.device = nil
            self.plan = nil
            self.device = try await UpdaterService.shared.device(on: port, in: checkout)
        }
    }

    func prepare(_ command: UpdaterCommand) {
        run("\(command.name)…") { checkout in
            self.status = nil
            self.transfer = nil
            self.plan = nil
            self.status = try await UpdaterService.shared.prepare(command, in: checkout)
            self.notice = "\(command.name) finished. No device was written."
        }
    }

    func preview() {
        guard let port, device?.port == port else { return }
        run("Validating the staged update…") { checkout in
            self.plan = nil
            let plan = try await UpdaterService.shared.preview(on: port, in: checkout)
            self.status = plan.status
            self.plan = plan
        }
    }

    func apply(_ plan: USBApplyPlan, acknowledged: Bool) {
        guard plan == self.plan, port == plan.port, acknowledged else { return }
        run("Applying firmware. Keep the PM5 connected and powered…") { checkout in
            let power = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                               reason: "Staged PM5 firmware update")
            defer { ProcessInfo.processInfo.endActivity(power) }
            self.plan = nil
            self.device = nil
            self.port = nil
            self.ports = nil
            let log = try await UpdaterService.shared.apply(plan, acknowledgedExclusiveAccess: acknowledged, in: checkout)
            // The old report and port may no longer describe the hardware after either reset.
            self.notice = log.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("PASS ") }.joined(separator: "\n")
            if self.notice?.isEmpty != false { self.notice = "Staged update complete. Refresh USB ports to read the running versions." }
        }
    }

    func exportFirmware() {
        let selectedBWM = includeBWM
        run("Validating wireless export…") { checkout in
            self.transfer = nil
            self.transfer = try await UpdaterService.shared.export(in: checkout, withBWM: selectedBWM)
        }
    }

    func revealFirmware(_ url: URL) {
        guard let transfer, let status, let checkout, canUseUpdater, transfer.urls.contains(url) else { return }
        run("Checking transfer files…") { _ in
            let files = try await Task.detached(priority: .userInitiated) {
                try TransferArtifacts.validate(in: checkout, status: status, includeBWM: transfer.bwmVersion != nil)
            }.value
            guard files.urls.contains(url) else { throw DesktopError.invalidArtifact }
            NSWorkspace.shared.activateFileViewerSelecting([url])
        }
    }

    func memory(_ slot: MemorySlot) -> MemoryFile? { slot == .reference ? reference : candidateMemory }

    func importMemory(_ url: URL, slot: MemorySlot) {
        guard busy == nil else { return }
        busy = "Reading local memory export…"
        error = nil
        let other = memory(slot == .reference ? .candidate : .reference)
        Task {
            defer { busy = nil }
            do {
                let (record, diff) = try await Task.detached(priority: .userInitiated) {
                    let imported = try MemoryFile.open(url)
                    return (imported, other.map { imported.compare(to: $0) })
                }.value
                switch slot {
                case .reference: reference = record
                case .candidate: candidateMemory = record
                }
                difference = diff
            } catch { self.error = error.localizedDescription }
        }
    }

    func clearMemory(_ slot: MemorySlot) {
        guard busy == nil else { return }
        switch slot {
        case .reference: reference = nil
        case .candidate: candidateMemory = nil
        }
        difference = nil
    }

    private func run(_ label: String, operation: @escaping (UpdaterCheckout) async throws -> Void) {
        guard canUseUpdater, let checkout else { return }
        busy = label
        error = nil
        notice = nil
        Task {
            defer { busy = nil }
            do { try await operation(checkout) }
            catch { self.error = error.localizedDescription }
        }
    }
}
