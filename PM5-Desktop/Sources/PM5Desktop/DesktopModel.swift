import AppKit
import Foundation
import Observation
import PM5DesktopCore

@MainActor @Observable final class DesktopModel {
    enum Page: String, CaseIterable, Identifiable {
        case device = "Device", firmware = "Firmware"
        case tags = "Tags", batch = "Batch Write", library = "Library", memory = "Compare"
        case antenna = "Antenna", traffic = "Traffic", emulate = "Emulate", console = "Console"

        static let groups: [(title: String, pages: [Page])] = [
            ("PM5", [.device, .firmware]),
            ("Tags", [.tags, .batch, .library, .memory]),
            ("Tools", [.antenna, .traffic, .emulate, .console])
        ]

        var id: Self { self }
        var icon: String {
            switch self {
            case .device: return "cable.connector"
            case .firmware: return "shippingbox"
            case .tags: return "wave.3.right"
            case .batch: return "list.number"
            case .library: return "books.vertical"
            case .memory: return "doc.on.doc"
            case .antenna: return "antenna.radiowaves.left.and.right"
            case .traffic: return "waveform"
            case .emulate: return "creditcard"
            case .console: return "terminal"
            }
        }
    }

    enum MemorySlot { case reference, candidate }
    enum Handoff { case airDrop, finder }

    /// The updater command that is running.
    struct Activity {
        fileprivate(set) var title: String
        let canCancel: Bool
        let startedAt = Date()
        fileprivate(set) var update: UpdateProgress?
        fileprivate(set) var log: [String] = []
    }

    /// What the last command did. It stays on screen until it is dismissed or replaced.
    struct Outcome {
        enum Kind { case success, failure, cancelled }
        let kind: Kind
        let title: String
        var detail: String?
        var log: [String] = []
    }

    /// What the Device page has to say about the connected PM5.
    enum DeviceState {
        case noDevice, severalDevices, needsFolder, unchecked
        case blocked(String), current(USBApplyPlan), older(USBApplyPlan), update(USBApplyPlan)
    }

    private static let folderKey = "FirmwareFolder"
    private static let maximumLogLines = 2_000

    let demo: Bool
    let session: PM5USBSession
    let batch = BatchWorkbench()
    var page = Page.device
    private(set) var activity: Activity?
    private(set) var outcome: Outcome?
    let console = DesktopConsoleState()

    var isChoosingFolder = false
    var candidate: UpdaterCheckout?
    private(set) var checkout: UpdaterCheckout?
    /// Offered again at the next launch. Trust itself is never remembered.
    private(set) var rememberedFolder: URL?

    private(set) var ports: [USBPort] = []
    var port: USBPort?
    private(set) var check: DeviceCheck?
    private(set) var verification: [VerificationCheck] = []

    private(set) var status: BuildStatus?
    var includesModule = false
    @ObservationIgnored lazy var news = DesktopFirmwareNews(defaults: defaults)

    var isOpeningMemory = false
    var openingSlot = MemorySlot.reference
    private var reference: MemoryFile?
    private var candidateMemory: MemoryFile?
    private(set) var difference: MemoryFile.Difference?
    /// A saved copy waiting to be written to a tag, chosen in the Library.
    var restoreRequest: MemoryFile?
    let library: LibraryWorkbench

    @ObservationIgnored let defaults: UserDefaults
    @ObservationIgnored let service = UpdaterService.shared
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private(set) var simulator: SimulatedPM5?

    init(demo: Bool, defaults: UserDefaults = .standard) {
        self.demo = demo
        self.defaults = defaults
        let root = demo ? FileManager.default.temporaryDirectory.appendingPathComponent("PM5 Desktop Demo-\(UUID())", isDirectory: true)
            : URL.applicationSupportDirectory.appendingPathComponent("PM5 Desktop", isDirectory: true)
        let backups = root.appendingPathComponent("Backups", isDirectory: true)
        session = PM5USBSession(backupFolder: backups)
        library = LibraryWorkbench(root: root, backupFolder: backups, demo: demo)
        guard demo else {
            rememberedFolder = defaults.string(forKey: Self.folderKey).map { URL(fileURLWithPath: $0, isDirectory: true) }
            return
        }
        simulator = SimulatedPM5()
        reference = try? DesktopFixtures.memory("memory-a")
        candidateMemory = try? DesktopFixtures.memory("memory-b")
        updateDifference()
        guard let sample = try? DesktopFixtures.device(), let status = try? DesktopFixtures.status(),
              let preview = try? DesktopFixtures.preview() else { return }
        self.status = status
        ports = [sample.port]
        port = sample.port
        let plan = try? USBApplyPlan.make(port: sample.port, discovered: [sample.port], device: sample, status: status,
                                          preview: preview, fpgaSHA256: String(repeating: "c", count: 64))
        check = DeviceCheck(device: sample, status: status, plan: plan, blocker: nil)
    }

    // MARK: - Folder

    /// The updater can run: a folder is trusted and nothing else is in progress.
    var canUseUpdater: Bool { checkout != nil && activity == nil && !demo }

    func selectCheckout(_ url: URL) {
        guard activity == nil, !demo else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do { candidate = try UpdaterCheckout.validate(url) } catch { fail("Couldn’t use this folder", error) }
    }

    func approveCheckout() {
        guard activity == nil, let candidate else { return }
        self.candidate = nil
        checkout = candidate
        rememberedFolder = candidate.root
        defaults.set(candidate.root.path, forKey: Self.folderKey)
        outcome = nil
        check = nil
        verification = []
        status = nil
        includesModule = false
        refreshStatus()
    }

    func trustRememberedFolder() {
        guard let rememberedFolder else { return }
        selectCheckout(rememberedFolder)
        approveCheckout()
    }

    // MARK: - Device

    var deviceState: DeviceState {
        if ports.isEmpty { return .noDevice }
        if ports.count > 1 { return .severalDevices }
        guard let check else { return checkout == nil && !demo ? .needsFolder : .unchecked }
        if let blocker = check.blocker { return .blocked(blocker) }
        guard let plan = check.plan else { return .unchecked }
        return check.isCurrent ? .current(plan) : check.wouldDowngrade ? .older(plan) : .update(plan)
    }

    func portsChanged(_ ports: [USBPort]) {
        self.ports = ports
        if port.map(ports.contains) != true { port = ports.count == 1 ? ports.first : nil }
        // An update restarts the PM5 and reads it again itself. After any other change it may be another PM5.
        if activity?.update == nil {
            check = nil
            verification = []
        }
    }

    func checkForUpdate() {
        run("Checking your PM5", failure: "Couldn’t check your PM5", usesUSB: true) { [self] checkout in
            check = nil
            verification = []
            let result = try await service.check(in: checkout)
            check = result
            status = result.status
            return nil
        }
    }

    func apply(_ plan: USBApplyPlan, acknowledged: Bool) {
        guard acknowledged else { return }
        guard plan == check?.plan else { return fail("Nothing was installed", DesktopError.stalePlan) }
        run("Updating your PM5", failure: "The update didn’t finish", canCancel: false, usesUSB: true,
            update: UpdateProgress(includesModule: plan.includesBWM)) { [self] checkout in
            let power = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled],
                                                               reason: "PM5 firmware update")
            defer { ProcessInfo.processInfo.endActivity(power) }
            check = nil
            verification = []
            try await service.apply(plan, acknowledgedExclusiveAccess: acknowledged, in: checkout, onOutput: output)
            // The PM5 restarted and may be on another port, so show what it runs now.
            check = try? await service.check(in: checkout)
            return Outcome(kind: .success, title: "Your PM5 is updated",
                           detail: "It restarted and reports the new versions.")
        }
    }

    func verify() {
        run("Verifying your PM5", failure: "Couldn’t verify your PM5", usesUSB: true) { [self] checkout in
            verification = []
            verification = try await service.verify(in: checkout)
            return nil
        }
    }

    // MARK: - Tags

    var canConnect: Bool { activity == nil && port != nil && session.state == .disconnected }

    func connect() {
        guard canConnect, let port else { return }
        let transport: PM5USBTransport = simulator ?? USBSerialTransport(path: port.rawValue)
        Task { await session.connect(over: transport) }
    }

    func disconnect() { Task { await session.disconnect() } }

    func findTag() {
        // The demo shows a different kind of tag each time.
        if session.tag != nil { simulator?.nextCard() }
        session.findTag()
    }

    // MARK: - Firmware

    /// The steps that would make every image ready, in order. Nil when preparing again cannot help.
    var missingSteps: [UpdaterCommand]? {
        guard let status, !status.pm5.hasLocalEdits, !status.bwm.hasLocalEdits else { return nil }
        var steps: [UpdaterCommand] = []
        if status.pm5.needsDownload { steps.append(.fetchReviewed) }
        if !status.pm5.isPrepared { steps.append(.build) }
        // A build made without module support does not need a module image.
        if !status.bwm.isPrepared, !(status.pm5.isPrepared && status.pm5.bwmEnabled == false) { steps.append(.bundledBWM) }
        return steps
    }

    func refreshStatus() {
        run("Reading the prepared firmware", failure: "Couldn’t read the prepared firmware") { [self] checkout in
            status = try await service.status(in: checkout)
            return nil
        }
    }

    func prepare(_ steps: [UpdaterCommand]) {
        guard !steps.isEmpty else { return }
        run("Preparing firmware", failure: "The firmware isn’t ready") { [self] checkout in
            check = nil
            verification = []
            var failure: Error?
            do {
                for step in steps {
                    switch step.arguments {
                    case UpdaterCommand.fetchReviewed.arguments: activity?.title = "Downloading the reviewed firmware sources"
                    case UpdaterCommand.build.arguments: activity?.title = "Building the PM5 OS"
                    default: activity?.title = "Selecting the module image"
                    }
                    try await service.prepare(step, in: checkout, onOutput: output)
                }
            } catch { failure = error }
            // A step that failed or was cancelled can still have replaced the old image.
            // A new task reads the status even though this one may be cancelled.
            status = await Task { try? await service.status(in: checkout) }.value
            if let failure { throw failure }
            guard missingSteps?.isEmpty == true else {
                return Outcome(kind: .success, title: "That step is finished",
                               detail: "The firmware isn’t ready yet. Use Prepare Firmware to build what’s missing.")
            }
            return Outcome(kind: .success, title: "Firmware is ready", detail: "Nothing was written to a PM5.")
        }
    }

    func runReport(_ command: UpdaterCommand, title: String, success: String, failure: String) {
        run(title, failure: failure) { [self] checkout in
            let report = try await service.report(command, in: checkout)
            record(report.split(whereSeparator: \.isNewline).map(String.init))
            return Outcome(kind: .success, title: success)
        }
    }

    func send(_ handoff: Handoff) {
        run("Preparing the files for your iPhone", failure: "Couldn’t prepare the files") { [self] checkout in
            let files = try await service.export(in: checkout, withBWM: includesModule)
            switch handoff {
            case .finder: NSWorkspace.shared.activateFileViewerSelecting(files.urls)
            case .airDrop:
                guard let airDrop = NSSharingService(named: .sendViaAirDrop), airDrop.canPerform(withItems: files.urls) else {
                    throw DesktopError.blocked("AirDrop isn’t available on this Mac. Use Show in Finder instead.")
                }
                airDrop.perform(withItems: files.urls)
            }
            return Outcome(kind: .success, title: "Ready to send", detail: files.urls.map(\.lastPathComponent).joined(separator: "\n"))
        }
    }

    // MARK: - Memory

    func memory(_ slot: MemorySlot) -> MemoryFile? { slot == .reference ? reference : candidateMemory }

    func memoryReport() -> String? {
        guard let reference, let candidateMemory else { return nil }
        return reference.comparisonReport(against: candidateMemory)
    }

    func openMemory(in slot: MemorySlot) {
        openingSlot = slot
        isOpeningMemory = true
    }

    func importMemory(_ url: URL, slot: MemorySlot) {
        Task {
            do { setMemory(try await Task.detached(priority: .userInitiated) { try MemoryFile.open(url) }.value, slot: slot) }
            catch { fail("Couldn’t open this file", error) }
        }
    }

    func setMemory(_ file: MemoryFile?, slot: MemorySlot) {
        switch slot {
        case .reference: reference = file
        case .candidate: candidateMemory = file
        }
        updateDifference()
    }

    private func updateDifference() {
        difference = reference.flatMap { reference in candidateMemory.map(reference.compare) }
    }

    // MARK: - Running commands

    /// False only while firmware is being written.
    var canClose: Bool { activity?.canCancel ?? true }
    var needsShutdown: Bool { activity != nil || session.state != .disconnected || library.needsShutdown }

    func cancel() {
        if activity?.canCancel == true { task?.cancel() }
    }

    /// Stops what can be stopped and leaves the PM5 idle before the app quits.
    func shutDown() async {
        cancel()
        await task?.value
        await session.disconnect()
        await library.shutDown()
    }

    func dismissOutcome() { outcome = nil }

    func fail(_ title: String, _ error: Error) {
        outcome = Outcome(kind: .failure, title: title, detail: error.localizedDescription)
    }

    func run(_ title: String, failure: String, canCancel: Bool = true, usesUSB: Bool = false,
             update: UpdateProgress? = nil, _ work: @escaping (UpdaterCheckout) async throws -> Outcome?) {
        guard canUseUpdater, let checkout else { return }
        outcome = nil
        activity = Activity(title: title, canCancel: canCancel, update: update)
        task = Task {
            var result: Outcome?
            do {
                // The updater needs the port the Tags page may be holding.
                if usesUSB { await session.disconnect() }
                result = try await work(checkout)
            } catch DesktopError.cancelled {
                result = Outcome(kind: .cancelled, title: "Cancelled", detail: "Nothing was written to a PM5.")
            } catch {
                result = Outcome(kind: .failure, title: failure, detail: error.localizedDescription)
            }
            result?.log = activity?.log ?? []
            outcome = result
            activity = nil
            task = nil
        }
    }

    var output: UpdaterOutput {
        { [weak self] lines in
            // The main queue keeps lines in order.
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.record(lines) } }
        }
    }

    private func record(_ lines: [String]) {
        guard var current = activity else { return }
        for line in lines {
            current.update?.read(line)
            // A progress meter replaces its previous reading instead of filling the log.
            if line.contains("%"), let last = current.log.last, last.contains("%"),
               line.prefix(while: { !$0.isNumber }) == last.prefix(while: { !$0.isNumber }) {
                current.log[current.log.count - 1] = line
            } else {
                current.log.append(line)
            }
        }
        current.log.removeFirst(max(0, current.log.count - Self.maximumLogLines))
        activity = current
    }
}
