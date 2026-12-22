import Foundation
import Combine
import Observation
#if canImport(UIKit)
import UIKit
#endif
import OSLog

/// iPhone-only PM5 driver. The binary link is serialized because the PM5 device
/// firmware accepts a single foreground RF command at a time. Background debug
/// messages and trace chunks are routed separately from awaited command replies.
@MainActor
final class PM5ViewModel: ObservableObject {
    enum RadioMode: String {
        case none = "Idle", lfWatch = "LF monitor", hfSniff = "HF 14443-A sniffer", hfEmulation = "HF 14443-A emulation", stopping = "Stopping (awaiting PM5 acknowledgement)"
    }

    enum TransportKind: String, CaseIterable {
        case bluetooth = "Bluetooth"
        case wifi = "Wi-Fi"
    }

    @Published private(set) var transport: TransportKind = .bluetooth
    @Published private(set) var nearby: [PM5BLECentral.NearbyDevice] = []
    @Published private(set) var connectionText = "Not connected"
    @Published private(set) var isConnected = false
    @Published private(set) var isConnecting = false
    @Published private(set) var isSearching = false
    @Published private(set) var isBusy = false
    @Published private(set) var isResponsive = false
    @Published private var rfSessionReady = false
    @Published private(set) var radioMode: RadioMode = .none
    struct LoadedEmulatorImage: Equatable {
        let name: String
        let tagType: UInt8
    }
    @Published private(set) var loadedEmulatorImage: LoadedEmulatorImage?
    @Published var tagWriteNotice: String?
    /// A tag change that a disconnect cut off after it began. It survives the reconnect, unlike other old-session errors.
    @Published var interruptedTagChangeWarning: String?
    private var linkTagOperation = false
    @Published private(set) var progress = ""
    @Published private(set) var version: String?
    @Published private(set) var capabilities: PM5Capabilities?
    @Published private(set) var compatibilityMessage = "Connect to check firmware compatibility."
    @Published private(set) var battery: PM5Battery?
    @Published private(set) var bleDetails: PM5BLESecurity?
    @Published private(set) var wifiSettings: PM5BWMNetworkStatus?
    @Published private(set) var autoOff: PM5BWMAutoOff?
    @Published private(set) var bwmInfo: PM5BWMInfo?
    @Published private(set) var pm5PowerSave: Bool?
    @Published private(set) var bwmPowerSave: Bool?
    @Published private(set) var wifiSleep: PM5BWMWiFiSleep?
    @Published private(set) var isIdentifying = false
    @Published private(set) var tagFoundCount = 0
    @Published private(set) var identifyStopRequested = false
    private var batteryReadAt: ContinuousClock.Instant?
    @Published private(set) var lastTag: ISO14443ATag?
    @Published private(set) var lastTypeV: PM5TypeVTag?
    @Published private(set) var lfFormat: PM5LFFormat = .em410x
    @Published private(set) var lastLFTag: PM5LFTag?
    @Published private(set) var lastTagDetails: PM5TagDetails?
    @Published private(set) var lastTypeVDetails: PM5TagDetails?
    @Published private(set) var lastOtherCard: PM5OtherCard?
    var lastLFID: String? { lastLFTag?.id }
    /// The fob that answered while a copy reads the blank, and the format being read.
    @Published var lfCopyRead: PM5LFTag?
    var lfCopyFormat: PM5LFFormat?
    /// The PM5 ended the copy's watch itself, because its button was pressed.
    var lfCopyEnded = false
    @Published private(set) var savedTags: [SavedTag] = []
    @Published private(set) var savedDumps: [SavedDump] = []
    private struct MemoryPresentation {
        let dump: SavedDump
        let ndefRecords: [PM5NDEFRecord]
    }
    // A decode must always belong to the same committed artifact as its bytes.
    @Published private var memoryPresentation: MemoryPresentation?
    var latestDump: SavedDump? { memoryPresentation?.dump }
    var ndefRecords: [PM5NDEFRecord] { memoryPresentation?.ndefRecords ?? [] }
    @Published private(set) var traceRecords: [PM5TraceRecord] = []
    @Published private(set) var traceAnalysis: [PM5TraceFrameAnalysis] = []
    @Published private(set) var traceIsHFA = false
    @Published private(set) var traceBytes: Data?
    @Published private(set) var traceLength = 0
    @Published private(set) var requiresFreshTrace = false
    @Published private(set) var isTraceProcessing = false
    static let maximumLogLines = 2_000
    @Published private(set) var logs: [String] = []
    @Published var errorText: String? {
        didSet { if errorText != oldValue { errorToken = UUID() } }
    }
    /// Identity of the currently presented error; changes with each new error
    /// so alert dismissal can never erase a newer, identical message.
    @Published private(set) var errorToken = UUID()
    @Published private(set) var tagVaultError: String?
    @Published private(set) var dumpVaultError: String?
    @Published private(set) var isVaultBusy = false
    @Published private(set) var isVaultRecoveryBusy = false
    @Published private(set) var vaultInspection: PM5VaultStorage.RecoveryInspection?
    @Published private(set) var vaultRecoveryWorkflowMessage = ""
    @Published private(set) var isRecoveryReady = false
    @Published private(set) var recoveryError: String?
    @Published private(set) var recoveryInspection: PM5RecoveryJournal.RecoveryInspection?
    @Published private(set) var isRecoveryWorkflowBusy = false
    @Published private(set) var recoveryWorkflowMessage = ""
    @Published private(set) var pendingRFRecoveries: [PM5RecoveryJournal.RFMarker] = []
    var requiresRecoveryValidation: Bool { recoveryDocument.requiresFreshValidation }
    @Published private(set) var rfShutdownUnconfirmed = false
    @Published private(set) var isLifecycleTransitioning = false
    @Published private(set) var rfLifecycleMessage = ""
    /// True when a Stop handshake failed; another Stop attempt is allowed.
    @Published private(set) var stopFailed = false
    /// True while the RF start frame is still being handed to the transport.
    @Published private(set) var isStartingRF = false

    var vaultNeedsRecovery: Bool { tagVaultError != nil || dumpVaultError != nil }
    var isPresentingError: Bool {
        get { errorText != nil }
        set { if !newValue { errorText = nil } }
    }

    var vaultRecoveryMessage: String? {
        let errors = [tagVaultError, dumpVaultError].compactMap { $0 }
        return errors.isEmpty ? nil : errors.joined(separator: "\n")
    }

    /// MainActor only queues and publishes; all file work belongs to the vault.
    func retryVaultLoad() {
        guard !isBusy, !isVaultBusy, vaultNeedsRecovery else { return }
        enqueueVaultOperation { await self.loadVaults(onlyFailed: true) }
    }

    func prepareVaultRecovery(_ kind: PM5VaultStorage.VaultKind) async {
        guard !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            vaultRecoveryWorkflowMessage = "Wait for the current device or vault operation to finish, then retry."
            return
        }
        vaultInspection = nil
        isVaultRecoveryBusy = true
        enqueueVaultOperation {
            defer { self.isVaultRecoveryBusy = false }
            do {
                self.vaultInspection = try await self.vault.inspectDamagedVault(kind)
                self.vaultRecoveryWorkflowMessage = "Original bytes will be preserved before the unavailable vault is replaced."
            } catch {
                if let failure = error as? PM5VaultStorage.Failure { self.applyVaultSnapshot(failure.snapshot) }
                self.vaultRecoveryWorkflowMessage = error.localizedDescription
            }
        }
        await vaultTask?.value
    }

    func exportVaultEvidence(_ kind: PM5VaultStorage.VaultKind) async throws -> Data {
        try await vault.exportVaultEvidence(kind)
    }

    @discardableResult
    func recoverVault(_ kind: PM5VaultStorage.VaultKind, acknowledgeLoss: Bool) async -> Bool {
        guard acknowledgeLoss else {
            vaultRecoveryWorkflowMessage = "Confirm replacement of the damaged vault before continuing."
            return false
        }
        guard let inspection = vaultInspection, inspection.kind == kind,
              !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            vaultRecoveryWorkflowMessage = "Inspect the damaged vault again, then retry when the app is idle."
            return false
        }
        isVaultRecoveryBusy = true
        var succeeded = false
        enqueueVaultOperation {
            defer { self.isVaultRecoveryBusy = false }
            do {
                let snapshot = try await self.vault.recoverDamagedVault(kind, inspectionID: inspection.id, acknowledgeLoss: true)
                self.applyVaultSnapshot(snapshot)
                self.vaultInspection = nil
                self.vaultRecoveryWorkflowMessage = "Original preserved. The selected vault is now empty and ready for use."
                succeeded = true
            } catch {
                if let failure = error as? PM5VaultStorage.Failure { self.applyVaultSnapshot(failure.snapshot) }
                self.vaultRecoveryWorkflowMessage = error.localizedDescription
            }
        }
        await vaultTask?.value
        return succeeded
    }

    private func loadVaults(onlyFailed: Bool) async {
        let previousMessage = vaultRecoveryMessage
        let result = await vault.load(onlyFailed: onlyFailed)
        applyVaultSnapshot(result)
        if errorText == nil || errorText == previousMessage { errorText = vaultRecoveryMessage }
    }

    private func enqueueVaultOperation(_ work: @escaping @MainActor () async -> Void) {
        let previous = vaultTask
        vaultOperationCount += 1
        isVaultBusy = true
        vaultTask = Task {
            if let previous { await previous.value }
            await work()
            self.vaultOperationCount -= 1
            self.isVaultBusy = self.vaultOperationCount > 0
        }
    }

    /// Useful for deterministic orchestration tests; does not block MainActor.
    func waitForVaultOperations() async { await vaultTask?.value }
    func waitForDeviceOperation() async { await (osFlashTask ?? operationTask)?.value }

    @discardableResult
    private func applyVaultSnapshot(_ snapshot: PM5VaultStorage.Snapshot) -> Bool {
        guard snapshot.version > vaultVersion else { return false }
        vaultVersion = snapshot.version
        savedTags = snapshot.tags
        savedDumps = snapshot.dumps
        tagVaultError = snapshot.tagError
        dumpVaultError = snapshot.dumpError
        if let current = memoryPresentation {
            memoryPresentation = savedDumps.first(where: { $0.id == current.dump.id }).map {
                MemoryPresentation(dump: $0, ndefRecords: current.ndefRecords)
            }
        }
        return true
    }

    private func presentStorageFailure(_ error: Error, prefix: String) {
        if let failure = error as? PM5VaultStorage.Failure { applyVaultSnapshot(failure.snapshot) }
        errorText = "\(prefix): \(error.localizedDescription)"
    }

    @discardableResult
    func restoreVault(_ operation: @escaping (PM5VaultStorage) async throws -> PM5VaultStorage.Snapshot) async -> Bool {
        guard appIsActive, !appLock.isLocked, !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            errorText = "Unlock Companion and wait for current operations to finish before changing the vault."
            return false
        }
        guard !Task.isCancelled else { return false }
        var committed = false
        enqueueVaultOperation {
            guard !Task.isCancelled, self.appIsActive, !self.appLock.isLocked else { return }
            do {
                let snapshot = try await operation(self.vault)
                self.applyVaultSnapshot(snapshot)
                committed = true
            } catch is CancellationError { return }
            catch { self.presentStorageFailure(error, prefix: "Vault change failed") }
        }
        let job = vaultTask
        await withTaskCancellationHandler { await job?.value } onCancel: { job?.cancel() }
        return committed
    }

    func updateVaultTag(_ tag: SavedTag) async -> Bool {
        await restoreVault { try await $0.updateTag(tag) }
    }

    func updateVaultDump(_ dump: SavedDump) async -> Bool {
        await restoreVault { try await $0.updateDump(dump) }
    }

    func saveInventoryTags(_ tags: [SavedTag]) {
        guard !tags.isEmpty, !isBusy, !appLock.isLocked else { return }
        enqueueVaultOperation {
            do { self.applyVaultSnapshot(try await self.vault.addInventoryTags(tags)) }
            catch { self.presentStorageFailure(error, prefix: "Inventory save failed") }
        }
    }

    private var currentRFContext: PM5DeviceContext {
        connectedDeviceContext ?? PM5DeviceContext(transport: transport.rawValue, endpoint: "Unidentified peer")
    }

    func retryRecoveryLoad() { retryLocalStorage() }

    /// Retry protected-data failures together so one queued retry cannot hide
    /// the other's unlock/foreground notification.
    func retryLocalStorage() {
        guard !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        let reloadRecovery = !isRecoveryReady || recoveryError != nil
        let reloadVaults = vaultNeedsRecovery
        guard reloadRecovery || reloadVaults else { return }
        enqueueVaultOperation {
            if reloadRecovery { await self.loadRecoveryJournal() }
            if reloadVaults { await self.loadVaults(onlyFailed: true) }
            if reloadRecovery, self.isRecoveryReady, self.isConnected { self.connected() }
            self.resumeForegroundReconnect()
        }
    }

    func prepareDamagedRecovery() async {
        guard !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            recoveryWorkflowMessage = "Wait for the current device or vault operation to finish, then retry."
            return
        }
        isRecoveryWorkflowBusy = true
        defer { isRecoveryWorkflowBusy = false }
        do {
            let inspection = try await recoveryJournal.inspectDamagedJournal()
            recoveryInspection = inspection
            recoveryWorkflowMessage = inspection.sourceMissing
                ? "No original file will be preserved. Previous OTA and RF state cannot be reconstructed."
                : "The original file will be preserved in protected quarantine. Previous OTA and RF state cannot be reconstructed."
        } catch { recoveryWorkflowMessage = error.localizedDescription }
    }

    func exportRecoveryEvidence() async throws -> Data {
        try await recoveryJournal.exportRecoveryEvidence()
    }

    @discardableResult
    func recoverDamagedJournal(physicalStopConfirmed: Bool) async -> Bool {
        guard physicalStopConfirmed else {
            recoveryWorkflowMessage = "Confirm that all affected PM5 devices have been stopped or powered off first."
            return false
        }
        guard let inspection = recoveryInspection,
              !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            recoveryWorkflowMessage = "Inspect the damaged journal again, then retry when the app is idle."
            return false
        }
        isRecoveryWorkflowBusy = true
        defer { isRecoveryWorkflowBusy = false }
        isRecoveryReady = false
        disconnectTransport()
        do {
            let result = try await recoveryJournal.recoverDamagedJournal(
                inspectionID: inspection.id, physicalStopConfirmed: physicalStopConfirmed)
            applyRecoverySnapshot(result.snapshot, restoring: true)
            recoveryInspection = nil
            isRecoveryReady = true
            recoveryError = nil
            recoveryWorkflowMessage = result.quarantineFilename.map { "Original preserved as \($0). Reconnect for fresh device validation." }
                ?? "No journal file existed to preserve. An empty recovery journal was created. Reconnect for fresh device validation."
            return true
        } catch {
            // The sheet owns this workflow; show the failure there instead of
            // duplicating it in the root alert hidden behind the sheet.
            isRecoveryReady = false
            rfSessionReady = false
            recoveryError = "Recovery journal unavailable: \(error.localizedDescription)"
            recoveryWorkflowMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    func resolveOrphanedRFRecord(id: UUID, physicalStopConfirmed: Bool) async -> Bool {
        guard physicalStopConfirmed else {
            recoveryWorkflowMessage = "Confirm the PM5 for this record was stopped or powered off first."
            return false
        }
        guard isRecoveryReady, pendingRFRecoveries.contains(where: { $0.id == id }),
              !isBusy, !isVaultBusy, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else {
            recoveryWorkflowMessage = "This record changed or the app is busy; review the current records and retry."
            return false
        }
        isRecoveryWorkflowBusy = true
        defer { isRecoveryWorkflowBusy = false }
        disconnectTransport()
        do {
            let snapshot = try await recoveryJournal.resolveOrphanedRFMarker(id: id, physicalStopConfirmed: true)
            applyRecoverySnapshot(snapshot, restoring: true)
            recoveryWorkflowMessage = "Selected RF record resolved by physical-stop acknowledgement. Reconnect for fresh device validation."
            return true
        } catch {
            if case PM5RecoveryJournal.JournalError.staleRFRecord = error {
                recoveryWorkflowMessage = error.localizedDescription
            } else {
                isRecoveryReady = false
                rfSessionReady = false
                recoveryError = "Recovery journal unavailable: \(error.localizedDescription)"
                recoveryWorkflowMessage = error.localizedDescription
            }
            return false
        }
    }

    private func loadRecoveryJournal() async {
        let previousError = recoveryError
        do {
            let snapshot = try await recoveryJournal.load()
            applyRecoverySnapshot(snapshot, restoring: true)
            isRecoveryReady = true
            recoveryError = nil
            if errorText == previousError { errorText = nil }
        } catch { recoveryFailed(error) }
    }

    private func applyRecoverySnapshot(_ snapshot: PM5RecoveryJournal.Snapshot, restoring: Bool = false) {
        guard snapshot.version > recoveryRevision else { return }
        recoveryRevision = snapshot.version
        recoveryDocument = snapshot.document
        pendingRFRecoveries = snapshot.document.rfMarkers
        if snapshot.document.requiresFreshValidation {
            needsRFRecovery = true
            rfShutdownUnconfirmed = true
            rfLifecycleMessage = "Recovery journal replaced. Reconnect for Stop, field-off, and fresh protocol validation."
        }
        guard restoring else { return }
        firmwareUpdate.restoreVerification(snapshot.document.ota)
        if !osFlash.isRunning { osFlash.restore(snapshot.document.osFlash) }
        if !snapshot.document.rfContexts.isEmpty {
            needsRFRecovery = true
            rfShutdownUnconfirmed = true
            rfLifecycleMessage = "RF cleanup must be revalidated for: " + snapshot.document.rfContexts.map(\.description).joined(separator: ", ")
        }
    }

    private func recoveryFailed(_ error: Error) {
        isRecoveryReady = false
        rfSessionReady = false
        recoveryError = "Recovery journal unavailable: \(error.localizedDescription)"
        errorText = recoveryError
    }

    private func updateRecovery(_ change: @Sendable (PM5RecoveryJournal) async throws -> PM5RecoveryJournal.Snapshot) async throws {
        do { applyRecoverySnapshot(try await change(recoveryJournal)) }
        catch { recoveryFailed(error); throw error }
    }

    private func persistRFIntent() async throws {
        do { applyRecoverySnapshot(try await recoveryJournal.requireRFRecovery(currentRFContext)) }
        catch {
            // Capacity is actionable metadata, not an unreadable journal.
            if case PM5RecoveryJournal.JournalError.rfCapacityReached = error { throw error }
            recoveryFailed(error)
            throw error
        }
    }

    private func confirmRecovery(context: PM5DeviceContext, token: UUID?) async throws {
        guard let token else { return }
        do { applyRecoverySnapshot(try await recoveryJournal.confirmRFShutdown(context, token: token)) }
        catch { recoveryFailed(error); throw error }
    }

    private func recoveryMessageAfterConfirmation() -> String {
        if recoveryDocument.rfContexts.isEmpty {
            return "Stop and field-off sent; PM5 answered a fresh ping. RF output is not measured."
        }
        return "Current command session recovered. Other endpoints still require RF cleanup: " + recoveryDocument.rfContexts.map(\.description).joined(separator: ", ")
    }

    private let ble: any PM5BLETransport
    /// The last PM5 validated over Bluetooth, so one tap can reconnect without a scan.
    struct PM5KnownDevice: Equatable {
        let id: UUID
        let name: String
    }
    private static let lastBluetoothIDKey = "PM5LastBluetoothID"
    private static let lastBluetoothNameKey = "PM5LastBluetoothName"
    @Published private(set) var lastBluetoothDevice: PM5KnownDevice?
    private var requestedBluetoothDevice: PM5KnownDevice?
    private let defaults: UserDefaults
    /// Requiring or dropping pairing restarts the module's Bluetooth; that drop is expected.
    private var bleRestartExpected = false
    private let diagnosticLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "PM5Companion", category: "Device")
    let appLock: PM5AppLock
    let tuning = PM5TuningState()
    let dashboard: PM5DeviceDashboard
    let inventory: PM5InventoryState
    private static let reconnectKey = "PM5AutomaticReconnect"
    private let reconnectDelay: Duration
    private var reconnectTask: Task<Void, Never>?
    private var automaticConnection = false
    private var expectingBWMRestart = false
    @Published private(set) var isReconnectPending = false
    @Published var autoReconnectEnabled: Bool {
        didSet {
            defaults.set(autoReconnectEnabled, forKey: Self.reconnectKey)
            if !autoReconnectEnabled { cancelAutomaticReconnect() }
        }
    }
    var revalidationBlocker: String? {
        dashboard.requiresReconnect ? PM5DeviceHealth.reconnectMessage : nil
    }
    let firmwareUpdate = PM5FirmwareUpdateState()
    let osFlash = PM5OSFlashState()
    private var flashLink: PM5TransportFlashLink?
    private var osFlashTask: Task<Void, Never>?

    private var updateSessionBlocker: String? {
        if appLock.isLocked { return "Unlock Companion first." }
        if let revalidationBlocker { return revalidationBlocker }
        guard isRecoveryReady, recoveryError == nil else { return "Recovery state is unavailable. Resolve it in Device telemetry first." }
        if requiresRecoveryValidation { return "Reconnect to revalidate the PM5 first." }
        guard appIsActive, !isLifecycleTransitioning, !disconnectRequested, !isRecoveryWorkflowBusy else {
            return "Wait for the current session change to finish."
        }
        return nil
    }
    /// The first unmet condition for a BWM update; nil when the update may start.
    var firmwareUpdateBlocker: String? {
        guard firmwareUpdate.image != nil, firmwareUpdate.selectedImageSHA256 != nil else { return "Choose a firmware .bin first." }
        if firmwareUpdate.isImporting { return "Wait for the firmware image check to finish." }
        if let blocker = updateSessionBlocker { return blocker }
        guard isConnected else { return "Connect to the PM5 over Wi-Fi." }
        if transport == .bluetooth { return "Connected over Bluetooth. Disconnect and connect over Wi-Fi to update." }
        guard isResponsive, capabilities != nil else { return "Waiting for PM5 validation." }
        guard capabilities?.isPM5 == true, capabilities?.hasBWM == true else { return "This PM5 OS does not report BWM support." }
        guard PM5Capabilities.reportsReviewedOS(version ?? "") else {
            return "This PM5 OS build is not on the app's reviewed list. Update the BWM from a Mac with PM5-Updates instead."
        }
        guard connectedDeviceContext != nil else { return "The connected endpoint is unknown. Reconnect." }
        guard !isBusy, !isVaultBusy else { return "Wait for the current operation to finish." }
        return nil
    }
    var canUpdateFirmware: Bool { firmwareUpdateBlocker == nil }
    private let wifi: any PM5WiFiTransporting
    private(set) var connectionEpoch: UInt64 = 0
    private var requestedDeviceContext: PM5DeviceContext?
    private var backgroundedDeviceContext: PM5DeviceContext?
    private(set) var connectedDeviceContext: PM5DeviceContext?
    private var activeUploadID: UUID?
    private var acknowledgedUploadID: UUID?
    private var uploadIdleTimerWasDisabled: Bool?
    private let recoveryJournal: PM5RecoveryJournal
    private var recoveryStartupTask: Task<Void, Never>?
    private var recoveryDocument = PM5RecoveryJournal.Document()
    private var recoveryRevision: UInt64 = 0
    private let traceProcessor: any PM5TraceProcessing
    private var traceGeneration = UUID()
    private var traceProcessingTask: Task<Void, Never>?
    private var traceWorkerTask: Task<PM5ProcessedTrace, Error>?
    let vault: PM5VaultStorage
    private var vaultTask: Task<Void, Never>?
    private var vaultOperationCount = 0
    private var vaultVersion: UInt64 = 0
    private var decoder = PM5FrameDecoder()
    var canUseRF: Bool {
        !appLock.isLocked && !dashboard.requiresReconnect && isRecoveryReady && recoveryError == nil && !requiresRecoveryValidation &&
            appIsActive && !isLifecycleTransitioning && isConnected && !isVaultBusy && !disconnectRequested && isResponsive && rfSessionReady &&
            capabilities?.supportsRFProtocol == true
    }
    private var appIsActive = true
    private var needsRFRecovery = false
    private var foregroundRFActive = false
    private var backgroundCleanupTask: Task<Void, Never>?
    private var backgroundDeadlineTask: Task<Void, Never>?
    private var lifecycleToken: UUID?
    private var lifecycleDeadline: ContinuousClock.Instant?
    private let backgroundLease = PM5BackgroundLease()
    private let backgroundCleanupTimeout: Duration
    private var operationTask: Task<Void, Never>?
    private var disconnectRequested = false
    private var radioGeneration = UUID()
    private var deviceTraceIsHFA = false
    private lazy var session: PM5CommandSession = {
        let value = PM5CommandSession { [weak self] bytes, completion in
            guard let self, self.isConnected else {
                // Nothing was written; classify as pre-write so a healthy
                // session is not torn down by a stale in-flight request.
                completion(.failure(PM5PreWriteFailure(PM5CommandSession.SessionError.disconnected)))
                return
            }
            self.sendPacket(bytes, completion: completion)
        }
        value.onDesynchronized = { [weak self] in
            guard let self else { return }
            self.isResponsive = false
            self.errorText = "PM5 communication lost synchronization. Reconnect before continuing."
            self.log("Closing unsynchronized command stream")
            self.disconnectTransport()
        }
        return value
    }()
    private var downloadBuffer: PM5ChunkBuffer?
    private var downloadToken: UUID?

    convenience init() {
        self.init(ble: PM5BLECentral(), wifi: PM5WiFiTransport())
    }

    init(ble: any PM5BLETransport, wifi: any PM5WiFiTransporting,
         vault: PM5VaultStorage = PM5VaultStorage(),
         backgroundCleanupTimeout: Duration = .seconds(3),
         traceProcessor: any PM5TraceProcessing = PM5TraceProcessor(),
         recoveryJournal: PM5RecoveryJournal? = nil,
         defaults: UserDefaults = .standard, reconnectDelay: Duration = .seconds(5),
         appLock: PM5AppLock? = nil) {
        self.appLock = appLock ?? PM5AppLock(defaults: defaults)
        self.dashboard = PM5DeviceDashboard(defaults: defaults)
        self.inventory = PM5InventoryState(vault: vault)
        self.reconnectDelay = reconnectDelay
        self.autoReconnectEnabled = defaults.bool(forKey: Self.reconnectKey)
        self.recoveryJournal = recoveryJournal ?? vault.recoveryJournal
        self.traceProcessor = traceProcessor
        self.backgroundCleanupTimeout = backgroundCleanupTimeout
        self.ble = ble
        self.wifi = wifi
        self.vault = vault
        self.defaults = defaults
        self.appLock.onUnlock = { [weak self] in self?.resumeForegroundReconnect() }
        if let id = defaults.string(forKey: Self.lastBluetoothIDKey).flatMap(UUID.init(uuidString:)),
           let name = defaults.string(forKey: Self.lastBluetoothNameKey) {
            lastBluetoothDevice = PM5KnownDevice(id: id, name: name)
        }
        ble.onDevicesChange = { [weak self] in
            guard self?.transport == .bluetooth else { return }
            self?.nearby = $0
        }
        ble.onStateChange = { [weak self] state in
            guard self?.transport == .bluetooth else { return }
            self?.updateConnectionText(state)
        }
        ble.onReady = { [weak self] in
            guard self?.transport == .bluetooth else { return }
            if let link = self?.flashLink { link.transportReady(); return }
            self?.connected()
        }
        ble.onDisconnect = { [weak self] reason in
            guard self?.transport == .bluetooth else { return }
            if let link = self?.flashLink { link.transportDisconnected(reason); return }
            self?.disconnected(reason)
        }
        ble.onBytes = { [weak self] bytes in
            guard self?.transport == .bluetooth else { return }
            if let link = self?.flashLink { link.transportBytes(bytes); return }
            self?.receive(bytes)
        }
        wifi.onStateChange = { [weak self] state in
            guard self?.transport == .wifi else { return }
            self?.isConnecting = state == .connecting
            switch state {
            case .connecting: self?.connectionText = "Connecting to BWM TCP service…"
            case .ready: self?.connectionText = "PM5 Wi-Fi TCP connected"
            case .disconnected(let reason): self?.connectionText = reason ?? "Wi-Fi disconnected"
            }
        }
        wifi.onReady = { [weak self] in
            guard self?.transport == .wifi else { return }
            if let link = self?.flashLink { link.transportReady(); return }
            self?.connected()
        }
        wifi.onDisconnect = { [weak self] reason in
            guard self?.transport == .wifi else { return }
            if let link = self?.flashLink { link.transportDisconnected(reason); return }
            self?.disconnected(reason)
        }
        wifi.onBytes = { [weak self] bytes in
            guard self?.transport == .wifi else { return }
            if let link = self?.flashLink { link.transportBytes(bytes); return }
            self?.receive(bytes)
        }
        log("Offline PM5 Companion ready. Scan for the BWM.")
        recoveryStartupTask = Task { await self.loadRecoveryJournal() }
        enqueueVaultOperation {
            await self.recoveryStartupTask?.value
            await self.loadVaults(onlyFailed: false)
        }
    }

    private var isValidatedIdleSession: Bool {
        !isBusy && !bleRestartExpected && radioMode == .none && session.isSynchronized && canUseRF
    }

    // Foreground, unlock and completion of the previous disconnect can arrive
    // in any order. Only an accepted schedule consumes the saved endpoint.
    private func resumeForegroundReconnect() {
        guard let device = backgroundedDeviceContext, !isConnected, !isConnecting,
              !isLifecycleTransitioning else { return }
        scheduleReconnect(to: device)
    }

    // A single foreground attempt, never a scan, command replay or flash retry.
    // The transport already bounds connection and service discovery. Only the
    // endpoint of this validated session is eligible, never the last edited IP.
    private func scheduleReconnect(to device: PM5DeviceContext) {
        guard autoReconnectEnabled, appIsActive, !appLock.isLocked, device.transport == transport.rawValue,
              isRecoveryReady, recoveryError == nil, !requiresRecoveryValidation, !rfShutdownUnconfirmed,
              !osFlash.isInterrupted else { return }
        cancelAutomaticReconnect()
        isReconnectPending = true
        reconnectTask = Task { [weak self, reconnectDelay] in
            do { try await Task.sleep(for: reconnectDelay) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            self.isReconnectPending = false
            guard self.autoReconnectEnabled, self.appIsActive, !self.appLock.isLocked,
                  self.transport.rawValue == device.transport, !self.isConnected, !self.isConnecting,
                  !self.isSearching, !self.isBusy, !self.isRecoveryWorkflowBusy, !self.isLifecycleTransitioning,
                  self.isRecoveryReady, self.recoveryError == nil, !self.requiresRecoveryValidation,
                  !self.rfShutdownUnconfirmed, !self.osFlash.isInterrupted else { return }
            self.automaticConnection = true
            self.requestedDeviceContext = device
            switch self.transport {
            case .bluetooth:
                guard let id = UUID(uuidString: device.endpoint), self.ble.connectKnown(id) else {
                    self.requestedDeviceContext = nil
                    self.errorText = "Automatic reconnect could not reach this PM5. Use Find PM5."
                    return
                }
            case .wifi:
                do { self.wifi.connect(to: try self.wifiTarget(for: device)) }
                catch { self.requestedDeviceContext = nil; self.errorText = error.localizedDescription }
            }
        }
    }

    func cancelAutomaticReconnect() {
        backgroundedDeviceContext = nil
        reconnectTask?.cancel()
        reconnectTask = nil
        isReconnectPending = false
        if automaticConnection && isConnecting && !osFlash.isRunning { disconnectTransport() }
    }

    func waitForAutomaticReconnect() async { await reconnectTask?.value }

    func selectTransport(_ next: TransportKind) {
        guard appIsActive, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        guard !isConnected && !isConnecting && !isBusy else {
            errorText = "Disconnect the active PM5 connection before switching transport."
            return
        }
        guard transport != next else { return }
        cancelAutomaticReconnect()
        // Ignore asynchronous callbacks from the old transport after switching.
        transport = next
        requestedDeviceContext = nil
        requestedBluetoothDevice = nil
        connectedDeviceContext = nil
        ble.stopScan()
        ble.disconnect()
        wifi.disconnect(notify: false)
        isSearching = false
        connectionText = next == .wifi ? "Enter a local BWM IP address" : "Bluetooth ready"
        log("Selected direct \(next.rawValue) transport")
    }

    func scan() {
        guard appIsActive, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        guard !isConnected && !isConnecting && !isBusy else { return }
        cancelAutomaticReconnect()
        if transport != .bluetooth { selectTransport(.bluetooth) }
        ble.scan()
    }
    func stopScan() { ble.stopScan() }
    func connect(to id: UUID) {
        guard appIsActive, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        guard transport == .bluetooth, !isConnected, !isConnecting, !isBusy else { return }
        cancelAutomaticReconnect()
        automaticConnection = false
        requestedDeviceContext = PM5DeviceContext(transport: "Bluetooth", endpoint: id.uuidString)
        requestedBluetoothDevice = nearby.first { $0.id == id }.map { PM5KnownDevice(id: $0.id, name: $0.name) }
        ble.connect(to: id)
    }
    /// One tap back to the last PM5 validated over Bluetooth, without a new scan.
    func reconnectLast() {
        guard appIsActive, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        guard transport == .bluetooth, !isConnected, !isConnecting, !isBusy, let device = lastBluetoothDevice else { return }
        cancelAutomaticReconnect()
        automaticConnection = false
        requestedDeviceContext = PM5DeviceContext(transport: "Bluetooth", endpoint: device.id.uuidString)
        requestedBluetoothDevice = device
        if ble.connectKnown(device.id) { return }
        requestedDeviceContext = nil
        requestedBluetoothDevice = nil
        errorText = "That PM5 is not known to this iPhone's Bluetooth right now. Use Find PM5."
    }
    func forgetLastBluetoothDevice() {
        if transport == .bluetooth { cancelAutomaticReconnect() }
        defaults.removeObject(forKey: Self.lastBluetoothIDKey)
        defaults.removeObject(forKey: Self.lastBluetoothNameKey)
        lastBluetoothDevice = nil
    }
    func connectWiFi(host: String, port: String) {
        guard appIsActive, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { return }
        guard !isConnected && !isConnecting && !isBusy, transport == .wifi else {
            errorText = "Disconnect first, then select Wi-Fi."
            return
        }
        do {
            let target = try PM5NetworkTarget(address: host, port: port)
            cancelAutomaticReconnect()
            automaticConnection = false
            requestedDeviceContext = PM5DeviceContext(transport: "Wi-Fi", endpoint: "\(target.address):\(target.port)")
            log("Connecting to private BWM Wi-Fi address \(target.address):\(target.port)")
            wifi.connect(to: target)
        } catch { errorText = error.localizedDescription }
    }

    private func sendPacket(_ data: Data, completion: @escaping (Result<Void, Error>) -> Void) {
        switch transport {
        case .bluetooth: ble.send(data, completion: completion)
        case .wifi: wifi.send(data, completion: completion)
        }
    }

    func invalidateCommandStream() {
        markRFShutdownUnconfirmed()
        rfSessionReady = false
        isResponsive = false
        let pending = session.hasPending
        session.invalidate(PM5CommandSession.SessionError.unsynchronized)
        if !pending { disconnectTransport() }
    }

    private func disconnectTransport() {
        switch transport {
        case .bluetooth: ble.disconnect()
        case .wifi: wifi.disconnect(notify: true)
        }
    }

    func disconnect() {
        guard !osFlash.isRunning else { errorText = "Wait for the PM5 OS update to finish."; return }
        guard !firmwareUpdate.isUpdating else {
            errorText = "Wait for the firmware upload to finish before disconnecting."
            return
        }
        if isReconnectPending || backgroundedDeviceContext != nil { cancelAutomaticReconnect(); return }
        guard !disconnectRequested else { return }
        guard isConnected else { disconnectTransport(); return }
        beginSessionCleanup(message: "Stopping PM5 activity before disconnecting…")
    }

    private func updateConnectionText(_ state: PM5BLECentral.ConnectionState) {
        // The adapter publishes acceptance synchronously, before connect returns.
        // Keep the accepted peer context immutable through service discovery.
        isConnecting = state == .connecting || state == .discovering
        switch state {
        case .bluetoothUnavailable(let reason): connectionText = reason
        case .idle: connectionText = "Bluetooth ready"
        case .scanning: connectionText = "Scanning nearby BLE devices"
        case .connecting: connectionText = "Connecting…"
        case .discovering: connectionText = "Finding PM5 service…"
        case .ready: connectionText = "PM5 BLE connected"
        case .disconnected: connectionText = "Disconnected"
        }
        isSearching = state == .scanning
    }

    private func connected() {
        guard appIsActive, !appLock.isLocked, !isLifecycleTransitioning, !isRecoveryWorkflowBusy else { disconnectTransport(); return }
        cancelTraceProcessing()
        connectedDeviceContext = requestedDeviceContext
        restoreTuningBaselines()
        isConnecting = false
        connectionEpoch &+= 1
        disconnectRequested = false
        bleRestartExpected = false
        operationTask?.cancel()
        session.reset()
        isConnected = true
        isResponsive = false
        rfSessionReady = false
        version = nil
        capabilities = nil
        traceLength = 0
        deviceTraceIsHFA = false
        clearScanResults()
        loadedEmulatorImage = nil
        compatibilityMessage = "Checking firmware protocol and capabilities…"
        decoder.reset()
        log(transport == .bluetooth ? "BLE AE86 / AE88 connected" : "Direct Wi-Fi TCP connected")
        run("Checking PM5 firmware", requiresRecovery: false) {
            await self.recoveryStartupTask?.value
            try Task.checkCancellation()
            guard self.isRecoveryReady, self.recoveryError == nil else { throw PM5RecoveryJournal.JournalError.needsReload }
            let context = self.currentRFContext
            let resetID = self.recoveryDocument.resetID
            let marker = self.recoveryDocument.rfToken(for: context)
            let recoverRF = self.needsRFRecovery || self.rfShutdownUnconfirmed || marker != nil
            // A fresh capture authorizes only this connection, not a later peer
            // or another transport that may point at the same PM5.
            if self.recoveryDocument.sessionOnlyTraces == true || marker != nil || resetID != nil {
                self.requiresFreshTrace = true
            }
            if recoverRF {
                try await self.sendControl(PM5Command.breakLoop)
                try await self.sendControl(PM5Command.hfDropField)
            }
            let ping = try await self.request(PM5Wire.Command.ping, label: "Ping")
            guard ping.status == 0 else { throw PM5FeatureError.invalidResponse("Ping returned \(ping.status)") }
            self.isResponsive = true
            if recoverRF {
                try await self.confirmRecovery(context: context, token: marker)
                try Task.checkCancellation()
                self.rfShutdownUnconfirmed = !self.recoveryDocument.rfContexts.isEmpty
                self.needsRFRecovery = self.rfShutdownUnconfirmed
                self.rfLifecycleMessage = self.recoveryMessageAfterConfirmation()
            }
            self.log("PM5 ping OK over \(self.transport.rawValue)")
            try await self.getVersion()
            let reply = try await self.request(PM5Command.capabilities, label: "Capabilities")
            self.capabilities = try PM5Capabilities(reply: reply)
            let protocolMatches = self.capabilities?.supportsRFProtocol == true
            self.compatibilityMessage = protocolMatches
                ? "PM5 capability protocol v13 supported. Configuring RF session…"
                : "Device does not report a supported PM5 protocol. RF operations are disabled."
            if protocolMatches {
                // Keep RF unavailable if timeout setup fails, with an actionable reason.
                self.compatibilityMessage = "PM5 protocol supported; RF timeout setup incomplete. Reconnect to retry."
                let timeoutReply = try await self.request(0x011A, payload: Data(PM5Wire.le32(10_000)),
                                                         label: "Set HF field inactivity timeout")
                try self.ensureSuccess(timeoutReply, context: "HF field inactivity timeout")
                if let resetID {
                    try Task.checkCancellation()
                    try await self.updateRecovery { try await $0.confirmFreshValidation(resetID: resetID) }
                    try Task.checkCancellation()
                }
                try await self.confirmOSFlash()
                try Task.checkCancellation()
                self.rfSessionReady = true
                self.compatibilityMessage = "PM5 capability protocol v13 supported. RF features enabled according to device capabilities."
                if self.transport == .bluetooth, let device = self.requestedBluetoothDevice {
                    self.defaults.set(device.id.uuidString, forKey: Self.lastBluetoothIDKey)
                    self.defaults.set(device.name, forKey: Self.lastBluetoothNameKey)
                    self.lastBluetoothDevice = device
                }
            }
            if protocolMatches, self.automaticConnection, self.capabilities?.hasBWM == true,
               self.firmwareUpdate.uploadPhase == .acknowledged, self.firmwareUpdate.awaitingVerification,
               self.firmwareUpdate.verificationRecord?.device == context {
                _ = try await self.refreshRunningBWMVersion()
            }
            if self.capabilities?.hasBWM == true { try await self.getBattery() }
        }
    }

    private func disconnected(_ reason: String?) {
        loadedEmulatorImage = nil
        let device = connectedDeviceContext
        let idleDrop = !automaticConnection && isValidatedIdleSession
        if lifecycleToken != nil { backgroundedDeviceContext = nil }
        let acknowledgedRestart = expectingBWMRestart && firmwareUpdate.uploadPhase == .acknowledged
        expectingBWMRestart = false
        cancelTraceProcessing()
        inventory.stop()
        tuning.reset()
        dashboard.disconnected()
        if foregroundRFActive || radioMode != .none {
            markRFShutdownUnconfirmed()
        }
        finishBackgroundCleanup(cancel: true)
        foregroundRFActive = false
        if let id = activeUploadID {
            if firmwareUpdate.verificationRecord?.id == id {
                if firmwareUpdate.uploadPhase == .uploading {
                    firmwareUpdate.verificationStatus = .uploadInterrupted
                    firmwareUpdate.message = "Upload interrupted. Reconnect and restart the entire upload; no chunks will be retried."
                } else {
                    firmwareUpdate.message = acknowledgedUploadID == id
                        ? "Upload acknowledged. Reconnect to the recorded device endpoint and read its BWM version."
                        : "Finalization outcome unknown. " + PM5FirmwareUpdateState.unknownFinalizationGuidance(at: "the recorded device endpoint")
                }
            } else {
                if let entry = recoveryDocument.ota, entry.record.id == id {
                    firmwareUpdate.restoreVerification(entry)
                }
                firmwareUpdate.message = "Upload interrupted. Reconnect and restart the entire upload; no chunks will be retried."
            }
            endFirmwareUpload(id: id)
        }
        connectedDeviceContext = nil
        requestedDeviceContext = nil
        requestedBluetoothDevice = nil
        isConnecting = false
        firmwareUpdate.runningVersion = nil
        connectionEpoch &+= 1
        disconnectRequested = false
        operationTask?.cancel()
        operationTask = nil
        isConnected = false
        isResponsive = false
        rfSessionReady = false
        isBusy = false
        isStartingRF = false
        radioMode = .none
        stopFailed = false
        progress = ""
        battery = nil
        batteryReadAt = nil
        isIdentifying = false
        bleDetails = nil
        wifiSettings = nil
        autoOff = nil
        bwmInfo = nil
        pm5PowerSave = nil
        bwmPowerSave = nil
        wifiSleep = nil
        version = nil
        capabilities = nil
        compatibilityMessage = "Connect to check firmware compatibility."
        traceLength = 0
        downloadBuffer = nil
        downloadToken = nil
        session.reset()
        decoder.reset()
        if bleRestartExpected {
            bleRestartExpected = false
            errorText = "The BWM restarted Bluetooth to apply the pairing change. Reconnect; iOS asks for the passkey when pairing is required."
        } else {
            if let device, idleDrop || acknowledgedRestart { scheduleReconnect(to: device) }
            resumeForegroundReconnect()
            if let reason, !isReconnectPending { errorText = reason }
        }
        log("PM5 disconnected" + (reason.map { ": \($0)" } ?? ""))
    }

    @discardableResult
    func run(_ description: String, requireRF: Bool = false, dropField: Bool = false,
             startsRF: Bool = true, requiresRecovery: Bool = true, onFinish: (() -> Void)? = nil,
             _ work: @escaping () async throws -> Void) -> Bool {
        guard appIsActive, !appLock.isLocked, !isLifecycleTransitioning else { errorText = "Unlock Companion and return to the foreground."; return false }
        if requiresRecovery, let revalidationBlocker { errorText = revalidationBlocker; return false }
        guard !requiresRecovery || (isRecoveryReady && recoveryError == nil && !requiresRecoveryValidation) else {
            errorText = requiresRecoveryValidation
                ? "Reconnect to revalidate PM5 before device commands."
                : recoveryError ?? "Wait for the recovery journal to load."
            return false
        }
        guard isConnected && !disconnectRequested else { errorText = "Connect to your PM5 first"; return false }
        guard !requireRF || !isVaultBusy else { errorText = "Wait for vault storage to finish before starting RF operations."; return false }
        guard !requireRF || canUseRF else { errorText = compatibilityMessage; return false }
        guard !session.hasPending && !isBusy && radioMode == .none else { errorText = "Stop the current operation first"; return false }
        isBusy = true
        foregroundRFActive = requireRF && startsRF
        // Another RF operation can repurpose the FPGA's emulator memory.
        if foregroundRFActive { loadedEmulatorImage = nil }
        progress = description
        let epoch = connectionEpoch
        operationTask = Task {
            defer {
                if self.connectionEpoch == epoch {
                    self.isBusy = false
                    self.foregroundRFActive = false
                    self.progress = ""
                    self.operationTask = nil
                }
                onFinish?()
            }
            var succeeded = false
            do {
                try Task.checkCancellation()
                if requireRF && startsRF {
                    try await self.persistRFIntent()
                    try Task.checkCancellation()
                    guard self.connectionEpoch == epoch, self.isConnected, !self.disconnectRequested else { throw CancellationError() }
                }
                try await work()
                succeeded = true
            }
            catch {
                guard self.connectionEpoch == epoch else { return }
                self.log("Operation ended: \(error.localizedDescription)")
                if !(error is CancellationError && self.disconnectRequested) {
                    self.errorText = error.localizedDescription
                }
                if self.capabilities == nil { self.compatibilityMessage = "Compatibility check incomplete. \(error.localizedDescription)" }
            }
            // Keep the operation lock until the field-off frame has actually
            // left the transport. Never send cleanup into a later session.
            if dropField && self.connectionEpoch == epoch && self.isConnected && !Task.isCancelled {
                do { try await self.sendControl(PM5Command.hfDropField) }
                catch {
                    guard self.connectionEpoch == epoch else { return }
                    self.errorText = "RF field shutdown could not be sent: \(error.localizedDescription)"
                    self.invalidateCommandStream()
                    return
                }
            }
            // Refresh only while we still own the command slot, never on a background timer.
            if succeeded, self.connectionEpoch == epoch, self.isConnected, !Task.isCancelled,
               !self.disconnectRequested, self.capabilities?.hasBWM == true,
               self.batteryReadAt.map({ $0.duration(to: .now) > .seconds(60) }) ?? true {
                try? await self.getBattery()
            }
        }
        return true
    }

    func request(_ command: UInt16, payload: Data = Data(),
                 label: String, timeout: TimeInterval = 12, allowDuringShutdown: Bool = false,
                 matches: @escaping (PM5Reply) -> Bool = { _ in true }) async throws -> PM5Reply {
        guard isConnected else { throw PM5FeatureError.invalidResponse("PM5 wireless link disconnected") }
        guard !disconnectRequested || allowDuringShutdown else { throw CancellationError() }
        try Task.checkCancellation()
        if let capabilities, !capabilities.supports(command) {
            throw PM5FeatureError.invalidResponse("This firmware does not include the requested PM5 feature.")
        }
        // CMD_PING echoes its payload. A fresh challenge rejects a delayed pong
        // from a prior ping (particularly the Stop handshake).
        let body = command == PM5Wire.Command.ping ? Data(UUID().uuidString.utf8) : payload
        guard body.count <= (capabilities?.maximumPayload ?? PM5Wire.maximumPayload) else {
            throw PM5Wire.WireError.payloadTooLarge
        }
        log("→ \(label) (0x\(String(format: "%04X", command)), \(body.count) bytes)")
        if command == PM5TypeA.reader || command == PM5Command.hf15Command {
            deviceTraceIsHFA = command == PM5TypeA.reader
            traceLength = 0
        }
        let epoch = connectionEpoch
        let response = try await session.request(command, payload: body, timeout: timeout,
                                                matches: { (command != PM5Wire.Command.ping || $0.payload == body) && matches($0) })
        try Task.checkCancellation()
        guard connectionEpoch == epoch, isConnected else { throw PM5CommandSession.SessionError.disconnected }
        guard !disconnectRequested || allowDuringShutdown else { throw CancellationError() }
        return response
    }

    func ensureSuccess(_ reply: PM5Reply, context: String) throws { try reply.requireSuccess(context) }

    /// BREAK_LOOP / HF_DROPFIELD have no direct response in the pinned firmware.
    func sendControl(_ command: UInt16, payload: Data = Data()) async throws {
        try Task.checkCancellation()
        let bytes = try PM5Wire.request(command: command, payload: payload)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sendPacket(bytes) { result in continuation.resume(with: result) }
        }
    }

    func ping() {
        run("Ping") {
            let result = try await self.request(PM5Wire.Command.ping, label: "Ping")
            try self.ensureSuccess(result, context: "Ping")
            self.isResponsive = true
            self.log("Ping successful")
        }
    }

    func readVersion() { run("Firmware version") { try await self.getVersion() } }
    func getVersion() async throws {
        let response = try await request(PM5Wire.Command.version, label: "Version")
        let result = try PM5DeviceInfo(response: response)
        version = result.version
        log("Firmware: \(result.version)")
    }

    func refreshBattery() { run("Battery telemetry") { try await self.getBattery() } }
    func getBattery() async throws {
        let response = try await request(PM5Command.battery, label: "Battery")
        battery = try PM5Battery(reply: response)
        batteryReadAt = .now
        if let battery, let connectedDeviceContext { dashboard.recordBattery(battery, device: connectedDeviceContext) }
        if let battery { log("BWM battery \(battery.chargePercent)% · \(battery.voltageMillivolts)mV · health \(battery.healthPercent)%") }
    }

    // MARK: - PM5 OS update

    func importOSImage(from url: URL) {
        let state = osFlash
        guard !isBusy, !state.isImporting else { errorText = "Wait for the current operation to finish."; return }
        state.isImporting = true
        state.image = nil
        state.filename = ""
        state.imageSHA256 = nil
        state.sectorCount = 0
        state.sectorsWritten = 0
        enqueueVaultOperation {
            defer { state.isImporting = false }
            do {
                let imported = try await self.vault.importOSImage(from: url)
                state.image = imported.image
                state.filename = url.lastPathComponent
                state.imageSHA256 = imported.sha256
                state.sectorCount = imported.image.sectorCount
                if state.record == nil {
                    state.message = "Check the SHA-256 against ./update.py status. The image label does not authenticate its publisher."
                }
            } catch {
                state.restore(self.recoveryDocument.osFlash)
                self.errorText = error.localizedDescription
            }
        }
    }

    private var osImageSelectionBlocker: String? {
        guard osFlash.image != nil, osFlash.imageSHA256 != nil else { return "Choose the PM5 OS file first." }
        if osFlash.isImporting { return "Wait for the image check to finish." }
        if osFlash.digestMatches == false { return "The pasted SHA-256 does not match this image." }
        return nil
    }

    private var osImageBlocker: String? {
        guard let image = osFlash.image else { return "Choose the PM5 OS file first." }
        guard PM5Capabilities.reviews(label: image.label), image.clean != 0 else {
            return "This image is not one of the app's reviewed builds."
        }
        return nil
    }

    var osFlashBlocker: String? {
        if let blocker = osImageSelectionBlocker { return blocker }
        if let blocker = updateSessionBlocker { return blocker }
        if osFlash.isInterrupted { return "An interrupted OS update is recorded. Check the recovery instructions below." }
        guard isConnected else { return "Connect to the PM5 over Wi-Fi or Bluetooth." }
        guard isResponsive, let capabilities else { return "Waiting for PM5 validation." }
        guard capabilities.isPM5, capabilities.hasBWM else { return "This PM5 OS does not report BWM support." }
        guard PM5Capabilities.reportsWirelessFlashBootrom(version ?? "") else {
            return "This PM5's bootrom is not on the app's list for wireless flashing. "
                + "Update bootrom and OS over USB with PM5-Updates (flash-bootrom, then flash-pm5)."
        }
        if let blocker = osImageBlocker { return blocker }
        if let battery, battery.isPresent, battery.gaugeOK, battery.chargePercent < 50, battery.chargingState == 0 {
            return "Charge the PM5 to at least 50% or connect USB power."
        }
        guard connectedDeviceContext != nil else { return "The connected endpoint is unknown. Reconnect." }
        guard !isBusy, !isVaultBusy, radioMode == .none, !firmwareUpdate.isUpdating else {
            return "Wait for the current operation to finish."
        }
        return nil
    }

    var osFlashRetryBlocker: String? {
        if let blocker = osImageSelectionBlocker { return blocker }
        if let blocker = osImageBlocker { return blocker }
        guard osFlash.isInterrupted else { return "No interrupted OS update is recorded." }
        guard !isConnected, !isConnecting else { return "Disconnect before retrying the recorded PM5." }
        guard !isBusy, !isVaultBusy else { return "Wait for the current operation to finish." }
        return updateSessionBlocker
    }

    private func wifiTarget(for device: PM5DeviceContext) throws -> PM5NetworkTarget {
        let endpoint = device.endpoint
        guard let colon = endpoint.lastIndex(of: ":") else { throw PM5FeatureError.invalidResponse("Invalid recorded Wi-Fi endpoint.") }
        return try PM5NetworkTarget(address: String(endpoint[..<colon]), port: String(endpoint[endpoint.index(after: colon)...]))
    }

    private func makeFlashLink(for device: PM5DeviceContext, isOpen: Bool) throws -> PM5TransportFlashLink {
        let endpoint = device.endpoint
        if device.transport == TransportKind.wifi.rawValue {
            let target = try wifiTarget(for: device)
            return PM5TransportFlashLink(isOpen: isOpen, openTransport: { [wifi] in wifi.connect(to: target); return true },
                                         closeTransport: { [wifi] in wifi.disconnect(notify: false) }, sendBytes: wifi.send)
        }
        if device.transport == TransportKind.bluetooth.rawValue, let id = UUID(uuidString: endpoint) {
            return PM5TransportFlashLink(isOpen: isOpen, openTransport: { [ble] in ble.connectKnown(id) },
                                         closeTransport: { [ble] in ble.disconnect() }, sendBytes: ble.send)
        }
        throw PM5FeatureError.invalidResponse("The recorded endpoint cannot be reopened.")
    }

    func startOSFlash() {
        if let blocker = osFlashBlocker { errorText = blocker; return }
        guard let device = connectedDeviceContext else { return }
        beginOSFlash(device: device, startsInOS: true)
    }

    func retryOSFlash() {
        if let blocker = osFlashRetryBlocker { errorText = blocker; return }
        guard let entry = osFlash.record, let kind = TransportKind(rawValue: entry.device.transport) else { return }
        if kind != transport { selectTransport(kind) }
        beginOSFlash(device: entry.device, startsInOS: false)
    }

    private func beginOSFlash(device: PM5DeviceContext, startsInOS: Bool) {
        guard let image = osFlash.image, let hash = osFlash.imageSHA256 else { return }
        let entry = PM5RecoveryJournal.OSFlashEntry(id: UUID(), filename: osFlash.filename, imageLabel: image.label,
            imageSHA256: hash, expectedOSLine: image.expectedOSLine, device: device, startedAt: Date(),
            phase: startsInOS ? .entering : .writing)
        // Own disconnects even while the journal commit is suspended. Do not send a frame until it succeeds.
        let link: PM5TransportFlashLink
        do { link = try makeFlashLink(for: device, isOpen: startsInOS) }
        catch { errorText = error.localizedDescription; return }
        cancelAutomaticReconnect()
        flashLink = link
        isBusy = true
        progress = "Updating PM5 OS"
        osFlash.isRunning = true
        osFlash.sectorsWritten = 0
        osFlash.message = "Recording the PM5 OS update…"
        #if canImport(UIKit)
        uploadIdleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        #endif
        osFlashTask = Task {
            do {
                if startsInOS {
                    try await self.updateRecovery { try await $0.startOSFlash(entry) }
                    self.osFlash.record = entry
                }
                try await PM5OSFlasher.run(image: image, link: link, startsInOS: startsInOS,
                    progress: self.osFlash.report, beforeFirstWrite: {
                        // A failed reconnect must not replace the image that may be on the device.
                        try await self.updateRecovery { journal in
                            if startsInOS { return try await journal.setOSFlashPhase(id: entry.id, phase: .writing) }
                            return try await journal.startOSFlash(entry)
                        }
                        self.osFlash.record = self.recoveryDocument.osFlash
                    }, afterVerification: {
                        // Once all CRCs match, even a background cancellation must not cancel this commit.
                        try await Task {
                            try await self.updateRecovery { try await $0.setOSFlashPhase(id: entry.id, phase: .verified) }
                        }.value
                        self.osFlash.record = self.recoveryDocument.osFlash
                    })
                self.dashboard.recordUpdate("PM5 OS", version: entry.imageLabel, outcome: "Written and checksum verified", device: device)
                self.finishOSFlash(reason: nil)
                self.connectionText = "PM5 is restarting. Reconnect to confirm the new OS."
                self.scheduleReconnect(to: device)
            } catch {
                let record = self.recoveryDocument.osFlash
                var reason = "PM5 OS update stopped: \(error.localizedDescription)"
                if record?.phase == .writing {
                    if error as? PM5OSFlasher.FlashError == .stillInOS {
                        reason += " Keep the PM5 powered. Connect normally to check the running OS."
                    } else {
                        reason += " The PM5 OS may be incomplete; keep the PM5 powered and use Retry."
                    }
                } else if record?.phase == .verified, record?.id == entry.id {
                    reason = "The bootloader verified the OS, but restart was not confirmed. Reconnect to check the running OS."
                } else if let record, record.phase == .entering, let failure = error as? PM5OSFlasher.FlashError {
                    switch failure {
                    case .unsupportedBootrom, .wrongChip, .stillInOS:
                        try? await self.updateRecovery { try await $0.clearOSFlash(id: record.id) }
                        reason += " No OS writes were attempted. Connect normally to check the PM5."
                    case .bootloaderUnreachable:
                        reason += " No OS writes were attempted. If necessary, power-cycle the PM5 and check its bootrom over USB."
                    default: break
                    }
                }
                let outcome = record?.id != entry.id || record?.phase == .entering ? "Failed before writing" :
                    (record?.phase == .verified ? "Written and checksum verified" : "Interrupted")
                self.dashboard.recordUpdate("PM5 OS", version: entry.imageLabel, outcome: outcome, device: device)
                self.finishOSFlash(reason: reason)
            }
        }
    }

    private func finishOSFlash(reason: String?) {
        flashLink?.close()
        flashLink = nil
        osFlash.isRunning = false
        osFlash.phase = nil
        #if canImport(UIKit)
        if let previous = uploadIdleTimerWasDisabled { UIApplication.shared.isIdleTimerDisabled = previous }
        #endif
        uploadIdleTimerWasDisabled = nil
        osFlashTask = nil
        osFlash.restore(recoveryDocument.osFlash)
        disconnected(reason)
    }

    private func confirmOSFlash() async throws {
        guard let entry = recoveryDocument.osFlash, entry.device == connectedDeviceContext else { return }
        let line = PM5Capabilities.line("OS", in: version ?? "")
        let reported = line?.split(maxSplits: 1, whereSeparator: { $0.isWhitespace }).dropFirst().first
        let matches = reported?.trimmingCharacters(in: .whitespaces) == entry.expectedOSLine
        guard matches || entry.phase == .entering else {
            if reported != nil {
                dashboard.recordUpdate("PM5 OS", version: entry.imageLabel, outcome: "Reported version differs", device: entry.device)
            }
            osFlash.message = "The PM5 runs a different OS than \(entry.filename) recorded for the last update."
            return
        }
        if entry.phase == .writing {
            osFlash.message = "The PM5 reports the expected version, but the interrupted write was not verified. Check the device over USB before dismissing this record."
            return
        }
        try await updateRecovery { try await $0.clearOSFlash(id: entry.id) }
        osFlash.restore(recoveryDocument.osFlash)
        if matches && entry.phase == .verified {
            dashboard.recordUpdate("PM5 OS", version: entry.imageLabel, outcome: "Reported version matches", device: entry.device)
            osFlash.message = "PM5 now runs \(entry.imageLabel). FPGA and BWM firmware were not changed; check them from a Mac."
        }
    }

    func dismissOSFlashRecord() {
        guard !isBusy, !isVaultBusy, !osFlash.isRunning, let entry = osFlash.record else { return }
        enqueueVaultOperation {
            do {
                try await self.updateRecovery { try await $0.clearOSFlash(id: entry.id) }
                self.osFlash.restore(self.recoveryDocument.osFlash)
            } catch { self.errorText = error.localizedDescription }
        }
    }

    // MARK: - BWM firmware update

    func importFirmware(from url: URL) {
        guard !isBusy, !firmwareUpdate.isImporting else {
            errorText = "Wait for the current operation to finish."; return
        }
        firmwareUpdate.isImporting = true
        firmwareUpdate.image = nil
        firmwareUpdate.filename = ""
        firmwareUpdate.selectedImageSHA256 = nil
        firmwareUpdate.message = "Reading and checking firmware image…"
        enqueueVaultOperation {
            defer { self.firmwareUpdate.isImporting = false }
            do {
                let imported = try await self.vault.importFirmware(from: url)
                self.firmwareUpdate.image = imported.image
                self.firmwareUpdate.selectedImageSHA256 = imported.sha256
                self.firmwareUpdate.filename = url.lastPathComponent
                self.firmwareUpdate.bytesSent = 0
                self.firmwareUpdate.message = "Image header checked. Use only firmware supplied for your BWM; header checks do not authenticate its publisher."
            } catch {
                self.firmwareUpdate.message = PM5FirmwareUpdateState.selectImagePrompt
                self.errorText = error.localizedDescription
            }
        }
    }

    func readBWMVersion() {
        run("Reading BWM firmware version") { _ = try await self.refreshRunningBWMVersion() }
    }

    func refreshRunningBWMVersion() async throws -> String {
        firmwareUpdate.runningVersion = nil
        guard capabilities?.supportsRFProtocol == true else {
            throw PM5FeatureError.invalidResponse("Validate a PM5 connection before reading its BWM version.")
        }
        let reply = try await request(PM5BWMFirmware.command, payload: Data([PM5BWMFirmware.version]),
                                      label: "BWM version", timeout: 8)
        let value = try PM5BWMFirmware.runningVersion(reply)
        let epoch = connectionEpoch
        let device = connectedDeviceContext
        // A later USB update or a different endpoint can change the live version,
        // but it cannot undo an already acknowledged and confirmed upload.
        if firmwareUpdate.awaitingVerification, let record = firmwareUpdate.verificationRecord {
            let evaluation = PM5FirmwareUpdateState()
            evaluation.verificationRecord = record
            evaluation.uploadPhase = firmwareUpdate.uploadPhase
            evaluation.evaluateRunningVersion(value, device: device)
            let status = evaluation.verificationStatus
            try await updateRecovery { try await $0.setVerification(id: record.id, status: status) }
            try Task.checkCancellation()
            guard connectionEpoch == epoch else { throw PM5CommandSession.SessionError.disconnected }
            // A device may already have run this version before an interrupted upload.
            if evaluation.uploadPhase == .acknowledged, status == .reportedVersionMatches || status == .versionMismatch {
                dashboard.recordUpdate("BWM", version: record.imageVersion,
                    outcome: status == .reportedVersionMatches ? "Reported version matches" : "Reported version differs", device: record.device)
            }
            firmwareUpdate.evaluateRunningVersion(value, device: device)
        } else {
            firmwareUpdate.runningVersion = value
        }
        log("BWM firmware: \(value)")
        return value
    }

    func updateBWMFirmware() {
        if let blocker = firmwareUpdateBlocker { errorText = blocker; return }
        guard let image = firmwareUpdate.image, let capabilities,
              let sha256 = firmwareUpdate.selectedImageSHA256, let device = connectedDeviceContext else { return }
        let record = PM5FirmwareUploadRecord(id: UUID(), filename: firmwareUpdate.filename,
            imageVersion: image.version, imageSHA256: sha256, device: device, startedAt: Date())
        run("Updating BWM firmware") {
            let state = self.firmwareUpdate
            let epoch = self.connectionEpoch
            let previousRecord = state.verificationRecord
            let previousStatus = state.verificationStatus
            let previousPhase = state.uploadPhase
            try await self.updateRecovery { try await $0.startUpload(record) }
            // The journal commit can finish after this connection is cancelled.
            // Publish the newest durable receipt independently of transport work;
            // never replace a newer upload that already owns the live UI.
            if self.activeUploadID == nil {
                state.restoreVerification(self.recoveryDocument.ota)
            }
            try Task.checkCancellation()
            guard self.connectionEpoch == epoch, self.isConnected, !self.disconnectRequested else { return }
            state.verificationRecord = record
            state.uploadPhase = .uploading
            state.verificationStatus = .awaitingVersion
            self.activeUploadID = record.id
            self.acknowledgedUploadID = nil
            state.isUpdating = true
            state.bytesSent = 0
            #if canImport(UIKit)
            self.uploadIdleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            #endif
            defer { self.endFirmwareUpload(id: record.id) }
            do {
                let versionReply = try await self.request(PM5BWMFirmware.command,
                    payload: Data([PM5BWMFirmware.version]), label: "BWM version", timeout: 8)
                state.runningVersion = try PM5BWMFirmware.runningVersion(versionReply)
                state.message = "Preparing the BWM update partition…"
                try await PM5BWMFirmware.upload(image, maximumPayload: capabilities.maximumPayload,
                    request: { payload, timeout in
                        guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { throw CancellationError() }
                        if payload.first == PM5BWMFirmware.end {
                            try await self.updateRecovery { try await $0.markFinalizing(id: record.id) }
                            try Task.checkCancellation()
                            guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { throw CancellationError() }
                            state.uploadPhase = .finalizing
                        }
                        return try await self.request(PM5BWMFirmware.command, payload: payload,
                                                      label: "BWM update", timeout: timeout)
                    }, progress: { sent in
                        guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                        state.bytesSent = sent
                        state.message = "Uploading \(sent) of \(image.bytes.count) bytes…"
                    }, finalizing: {
                        guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                        state.verificationRecord = record
                        state.verificationStatus = .awaitingVersion
                        state.message = "Finalizing \(record.filename). Reconnect to \(record.device.description) and read its version."
                    })
                guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                self.acknowledgedUploadID = record.id
                try await self.updateRecovery { try await $0.acknowledgeUpload(id: record.id) }
                try Task.checkCancellation()
                guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                state.uploadPhase = .acknowledged
                state.message = "Upload acknowledged. Reconnect to \(record.device.description) and read its version."
                self.expectingBWMRestart = true
                try await self.sendControl(0x0004)
                guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                self.disconnectTransport()
            } catch {
                // Disconnect already recorded the outcome. Never let an old task
                // change a later upload's receipt, message or idle-timer ownership.
                guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                if self.acknowledgedUploadID == record.id {
                    state.message = "Upload acknowledged for \(record.filename), but subsequent cleanup or journal update failed. Reconnect to \(record.device.description) and read its version."
                    self.disconnectTransport()
                    return
                }
                if !self.isRecoveryReady || self.recoveryError != nil {
                    state.verificationRecord = record
                    state.verificationStatus = .uploadInterrupted
                    state.message = "Upload stopped because recovery metadata could not be committed. Existing recovery data was preserved; reload it before further device operations."
                } else if state.verificationRecord?.id == record.id && state.uploadPhase != .uploading {
                    if self.isConnected && self.session.isSynchronized {
                        do { try await self.updateRecovery { try await $0.rejectUpload(id: record.id) } }
                        catch { return }
                        guard self.activeUploadID == record.id, self.connectionEpoch == epoch else { return }
                        self.dashboard.recordUpdate("BWM", version: record.imageVersion, outcome: "Interrupted", device: record.device)
                        state.verificationRecord = previousRecord
                        state.verificationStatus = previousStatus
                        state.uploadPhase = previousPhase
                        state.message = "Update could not finish: \(error.localizedDescription)"
                    } else {
                        state.message = "Finalization outcome unknown for \(record.filename). " + PM5FirmwareUpdateState.unknownFinalizationGuidance(at: record.device.description)
                    }
                } else {
                    state.verificationRecord = record
                    state.verificationStatus = .uploadInterrupted
                    state.message = "Upload stopped: \(error.localizedDescription) Reconnect and restart the complete upload."
                }
                if self.isConnected && self.session.isSynchronized {
                    _ = try? await self.request(PM5BWMFirmware.command, payload: Data([PM5BWMFirmware.abort]),
                                                label: "Restore BWM after interrupted update", timeout: 8)
                }
                if self.activeUploadID == record.id, self.connectionEpoch == epoch { self.log(state.message) }
            }
        }
    }

    private func endFirmwareUpload(id: UUID) {
        guard activeUploadID == id else { return }
        if let record = firmwareUpdate.verificationRecord, record.id == id {
            let outcome = acknowledgedUploadID == id ? "Acknowledged" :
                (firmwareUpdate.uploadPhase == .finalizing ? "Finalization unconfirmed" : "Interrupted")
            dashboard.recordUpdate("BWM", version: record.imageVersion, outcome: outcome, device: record.device)
        }
        #if canImport(UIKit)
        if let previous = uploadIdleTimerWasDisabled { UIApplication.shared.isIdleTimerDisabled = previous }
        #endif
        uploadIdleTimerWasDisabled = nil
        firmwareUpdate.isUpdating = false
        acknowledgedUploadID = nil
        activeUploadID = nil
    }

    func appDidEnterBackground() {
        guard appIsActive else { return }
        let eligible = autoReconnectEnabled && isValidatedIdleSession && !rfShutdownUnconfirmed && !osFlash.isInterrupted
        appIsActive = false
        appLock.lock()
        cancelAutomaticReconnect()
        backgroundedDeviceContext = eligible ? connectedDeviceContext : nil
        if osFlash.isRunning {
            // Bootloader sessions cannot receive NG stop/field-off frames.
            osFlashTask?.cancel()
            return
        }
        cancelTraceProcessing()
        needsRFRecovery = true
        rfSessionReady = false
        ble.stopScan()
        isSearching = false
        if firmwareUpdate.isUpdating {
            firmwareAppDidEnterBackground()
            return
        }
        beginSessionCleanup(message: "Stopping PM5 activity before suspension…")
    }

    /// Manual and background closure share one bounded owner and one ordered
    /// cleanup sequence. A finite RF operation also leaves a journal marker.
    private func beginSessionCleanup(message: String) {
        guard isConnected, lifecycleToken == nil else { return }
        if tuning.isRunning { stopTuning() }
        inventory.stop()
        stopIdentify()
        rfSessionReady = false
        if foregroundRFActive || radioMode != .none || recoveryDocument.rfToken(for: currentRFContext) != nil {
            markRFShutdownUnconfirmed()
        }
        let epoch = connectionEpoch
        let token = UUID()
        let active = operationTask
        lifecycleToken = token
        lifecycleDeadline = ContinuousClock.now.advanced(by: backgroundCleanupTimeout)
        isLifecycleTransitioning = true
        disconnectRequested = true
        rfLifecycleMessage = message
        backgroundLease.begin { [weak self] in
            guard self?.lifecycleToken == token else { return }
            self?.expireBackgroundCleanup()
        }
        backgroundDeadlineTask = Task {
            do { try await Task.sleep(for: self.backgroundCleanupTimeout) } catch { return }
            guard self.lifecycleToken == token else { return }
            self.expireBackgroundCleanup()
        }
        backgroundCleanupTask = Task {
            // Finish an accepted frame/request before appending control frames.
            // disconnectRequested prevents the foreground operation's next request.
            if let active { await active.value }
            guard self.canContinueBackgroundCleanup(token: token, epoch: epoch) else { return }
            let context = self.currentRFContext
            let marker = self.recoveryDocument.rfToken(for: context)
            do {
                try await self.sendControl(PM5Command.breakLoop)
                guard self.canContinueBackgroundCleanup(token: token, epoch: epoch) else { return }
                try await self.sendControl(PM5Command.hfDropField)
                guard self.canContinueBackgroundCleanup(token: token, epoch: epoch) else { return }
                let pong = try await self.request(PM5Wire.Command.ping, label: "Confirm background stop",
                                                  timeout: 3, allowDuringShutdown: true)
                try self.ensureSuccess(pong, context: "Background stop")
                try await self.confirmRecovery(context: context, token: marker)
                guard self.canContinueBackgroundCleanup(token: token, epoch: epoch) else { return }
                self.rfShutdownUnconfirmed = !self.recoveryDocument.rfContexts.isEmpty
                self.needsRFRecovery = self.rfShutdownUnconfirmed
                self.foregroundRFActive = false
                self.radioMode = .none
                self.stopFailed = false
                self.rfLifecycleMessage = self.recoveryMessageAfterConfirmation() + " Reconnect before continuing."
                self.finishBackgroundCleanup(cancel: false)
                self.disconnectTransport()
            } catch {
                guard self.lifecycleToken == token, self.connectionEpoch == epoch else { return }
                self.backgroundedDeviceContext = nil
                if self.rfShutdownUnconfirmed || self.foregroundRFActive || self.radioMode != .none {
                    self.markRFShutdownUnconfirmed()
                } else {
                    self.rfLifecycleMessage = "Session cleanup could not be confirmed. Reconnect before continuing."
                }
                self.finishBackgroundCleanup(cancel: false)
                self.disconnectTransport()
            }
        }
    }

    private func canContinueBackgroundCleanup(token: UUID, epoch: UInt64) -> Bool {
        guard lifecycleToken == token, connectionEpoch == epoch, isConnected else { return false }
        guard let deadline = lifecycleDeadline, ContinuousClock.now < deadline else {
            expireBackgroundCleanup()
            return false
        }
        return true
    }

    func appDidBecomeActive() {
        appIsActive = true
        retryLocalStorage()
        if !isConnected && needsRFRecovery {
            compatibilityMessage = "Reconnect to revalidate PM5 before starting RF operations."
        }
        resumeForegroundReconnect()
    }

    func waitForBackgroundCleanup() async { await backgroundCleanupTask?.value }

    /// Called by both the local deadline and iOS background-time expiration.
    func expireBackgroundCleanup() {
        guard lifecycleToken != nil else { return }
        backgroundedDeviceContext = nil
        needsRFRecovery = true
        if rfShutdownUnconfirmed { markRFShutdownUnconfirmed() }
        else { rfLifecycleMessage = "Session cleanup expired. Reconnect before continuing." }
        finishBackgroundCleanup(cancel: true)
        disconnectTransport()
    }

    private func markRFShutdownUnconfirmed() {
        rfShutdownUnconfirmed = true
        needsRFRecovery = true
        rfLifecycleMessage = "RF shutdown was not confirmed. Use PM5's physical stop/power controls if needed; reconnect to recover the command session."
    }

    private func finishBackgroundCleanup(cancel: Bool) {
        if cancel { backgroundCleanupTask?.cancel() }
        backgroundCleanupTask = nil
        backgroundDeadlineTask?.cancel()
        backgroundDeadlineTask = nil
        lifecycleToken = nil
        lifecycleDeadline = nil
        isLifecycleTransitioning = false
        backgroundLease.end()
    }

    func firmwareAppDidEnterBackground() {
        guard firmwareUpdate.isUpdating else { return }
        // iOS can suspend the transport. Stop rather than resume an ambiguous stream.
        session.invalidate(PM5CommandSession.SessionError.disconnected)
    }

    func refreshBLE() {
        run("BLE security status") {
            let response = try await self.request(PM5Command.bleSecurity, payload: Data([0]), label: "BLE status")
            self.bleDetails = try PM5BLESecurity(reply: response)
        }
    }

    func readStatus() {
        run("Hardware status") {
            self.traceLength = 0
            let response = try await self.request(PM5Wire.Command.status, label: "Hardware status", timeout: 22)
            try self.ensureSuccess(response, context: "Status")
            self.log("Hardware status complete")
        }
    }

    /// Reads BWM's current Wi-Fi state without changing its configuration.
    /// Action 2 is supported over BLE, Wi-Fi, or USB. This app uses BLE or Wi-Fi.
    func refreshWiFiStatus() {
        run("Checking BWM Wi-Fi") {
            let response = try await self.request(PM5BWMNetwork.command,
                                                  payload: PM5BWMNetwork.status(),
                                                  label: "BWM Wi-Fi status", timeout: 10)
            self.wifiSettings = try PM5BWMNetworkStatus(reply: response)
            if let settings = self.wifiSettings {
                self.log("BWM Wi-Fi: \(settings.stateDescription)"
                       + (settings.address.map { ", IPv4 \($0)" } ?? ""))
            }
        }
    }

    /// One-time Wi-Fi provisioning over *existing BLE*; no desktop client
    /// is involved. Do not retain the provided password in observable state,
    /// preferences, logs, or archive files. Stock BLE is plaintext; caller
    /// must obtain explicit user acknowledgement before invoking this method.
    /// Returns true when the setup request was accepted for sending; the
    /// caller may clear the entered password only in that case.
    @discardableResult
    func configureWiFi(ssid: String, password: String, port: String) -> Bool {
        guard transport == .bluetooth else {
            errorText = "Connect over Bluetooth to configure BWM Wi-Fi."
            return false
        }
        guard let serverPort = UInt16(port), serverPort != 0 else {
            errorText = "Enter a valid TCP port (1–65535)."
            return false
        }
        // Validate synchronously so sensitive payload contents never appear
        // in generic error messages or diagnostic logs.
        do {
            _ = try PM5BWMNetwork.start(ssid: ssid, password: password, port: serverPort)
        } catch {
            errorText = error.localizedDescription
            return false
        }
        run("Connecting BWM to Wi-Fi (may take 15 seconds)") {
            // Reconfiguration invalidates the old lease even if setup fails.
            // Do this only after run accepts the operation, not on invalid input.
            self.wifiSettings = nil
            let requestData = try PM5BWMNetwork.start(ssid: ssid, password: password, port: serverPort)
            let response = try await self.request(PM5BWMNetwork.command,
                                                  payload: requestData,
                                                  label: "BWM Wi-Fi setup (credentials omitted)", timeout: 65)
            var setupFailure: Error?
            do {
                try self.ensureSuccess(response, context: "Wi-Fi setup")
                self.log("BWM accepted Wi-Fi setup; checking DHCP lease")
            } catch {
                setupFailure = error
                self.log("\(error.localizedDescription) Checking current BWM Wi-Fi state.")
            }
            // A firmware error reply still leaves the stream synchronized.
            // Observe the resulting state without retrying setup or inferring a cause.
            do {
                let statusReply = try await self.request(PM5BWMNetwork.command,
                                                          payload: PM5BWMNetwork.status(),
                                                          label: "BWM Wi-Fi status", timeout: 15)
                self.wifiSettings = try PM5BWMNetworkStatus(reply: statusReply)
            } catch {
                throw setupFailure ?? error
            }
            if let settings = self.wifiSettings {
                self.log("BWM Wi-Fi: \(settings.stateDescription)"
                         + (settings.address.map { ", IPv4 \($0)" } ?? ""))
            }
            if let setupFailure { throw setupFailure }
        }
        return true
    }

    /// Reads the module's power and Bluetooth pairing settings without changing them.
    func refreshBWMSettings() {
        run("Reading BWM settings") {
            let power = try await self.request(PM5BWMAutoOff.command, payload: PM5BWMAutoOff.get(), label: "BWM auto power-off")
            self.autoOff = try PM5BWMAutoOff(reply: power)
            let response = try await self.request(PM5Command.bleSecurity, payload: Data([0]), label: "BLE status")
            self.bleDetails = try PM5BLESecurity(reply: response)
            // Before the reviewed December build, an empty 0x0180 *enables* power saving.
            if self.canReadBWMInfo {
                let pm5 = try await self.request(PM5PowerSave.command, payload: PM5PowerSave.get(), label: "PM5 power save", timeout: 3)
                self.pm5PowerSave = try? PM5PowerSave.state(pm5)
            } else {
                self.pm5PowerSave = nil
            }
            let bwm = try await self.request(PM5BWMPowerSave.command, payload: PM5BWMPowerSave.get(), label: "BWM power save", timeout: 8)
            self.bwmPowerSave = try? PM5BWMPowerSave.state(bwm)
            let sleep = try await self.request(PM5BWMWiFiSleep.command, payload: PM5BWMWiFiSleep.get(), label: "Wi-Fi modem sleep", timeout: 8)
            self.wifiSleep = try? PM5BWMWiFiSleep(reply: sleep)
        }
    }

    var canReadBWMInfo: Bool { PM5Capabilities.reportsBWMInfoOS(version ?? "") }

    func refreshBWMInfo() {
        guard canReadBWMInfo else { return }
        run("Reading BWM diagnostics") {
            let reply = try await self.request(PM5BWMInfo.command, label: "BWM diagnostics", timeout: 5)
            let info = try PM5BWMInfo(reply: reply)
            self.bwmInfo = info
            info.summaryLines.forEach(self.log)
        }
    }

    func setPM5PowerSave(_ on: Bool) {
        run("Setting PM5 power save") {
            let reply = try await self.request(PM5PowerSave.command, payload: PM5PowerSave.set(on), label: "PM5 power save", timeout: 3)
            try self.ensureSuccess(reply, context: "PM5 power save")
            self.pm5PowerSave = try PM5PowerSave.state(reply)
        }
    }

    func setBWMPowerSave(_ on: Bool) {
        run("Setting BWM power save") {
            let reply = try await self.request(PM5BWMPowerSave.command, payload: PM5BWMPowerSave.set(on), label: "BWM power save", timeout: 8)
            try self.ensureSuccess(reply, context: "BWM power save")
            self.bwmPowerSave = try PM5BWMPowerSave.state(reply)
        }
    }

    func setWiFiSleep(_ mode: PM5BWMWiFiSleep.Mode) {
        run("Setting Wi-Fi modem sleep") {
            let reply = try await self.request(PM5BWMWiFiSleep.command, payload: PM5BWMWiFiSleep.set(mode), label: "Wi-Fi modem sleep", timeout: 8)
            try self.ensureSuccess(reply, context: "Wi-Fi modem sleep")
            self.wifiSleep = try PM5BWMWiFiSleep(reply: reply)
        }
    }

    func setBWMCharging(_ on: Bool) {
        run(on ? "Resuming charging" : "Pausing charging") {
            let reply = try await self.request(PM5BWMCharge.command, payload: PM5BWMCharge.set(on), label: "BWM charging", timeout: 3)
            try self.ensureSuccess(reply, context: "BWM charging")
            try PM5BWMCharge.check(reply)
            try await self.getBattery()
        }
    }

    func setAutoOff(enabled: Bool, idleSeconds: UInt32, unplugPowersOff: Bool) {
        let payload: Data
        do { payload = try PM5BWMAutoOff.set(enabled: enabled, idleSeconds: idleSeconds, unplugPowersOff: unplugPowersOff) }
        catch { errorText = error.localizedDescription; return }
        run("Saving BWM power settings") {
            let reply = try await self.request(PM5BWMAutoOff.command, payload: payload, label: "BWM auto power-off")
            try self.ensureSuccess(reply, context: "Auto power-off")
            self.autoOff = try PM5BWMAutoOff(reply: reply)
        }
    }

    /// Stopping Wi-Fi over the Wi-Fi link itself would close this socket before the reply.
    func stopBWMWiFi() {
        guard transport == .bluetooth else {
            errorText = "Connect over Bluetooth to turn BWM Wi-Fi off; stopping it over Wi-Fi closes this connection before the reply arrives."
            return
        }
        run("Turning BWM Wi-Fi off") {
            let reply = try await self.request(PM5BWMNetwork.command, payload: PM5BWMNetwork.stop(),
                                               label: "BWM Wi-Fi stop", timeout: 10)
            try self.ensureSuccess(reply, context: "Wi-Fi stop")
            let statusReply = try await self.request(PM5BWMNetwork.command, payload: PM5BWMNetwork.status(),
                                                     label: "BWM Wi-Fi status", timeout: 10)
            self.wifiSettings = try PM5BWMNetworkStatus(reply: statusReply)
        }
    }

    /// Returns true once the change was accepted for sending. The request label stands
    /// in for the passkey, so the digits never reach the log.
    @discardableResult
    func enableBLEPairing(passkey: String) -> Bool {
        do { _ = try PM5BLESecurity.passkey(passkey) }
        catch { errorText = error.localizedDescription; return false }
        run("Requiring Bluetooth pairing") {
            // The key must be in place first; a rejected KEY means PAIRING is never sent.
            let keyReply = try await self.request(PM5Command.bleSecurity, payload: try PM5BLESecurity.passkey(passkey),
                                                  label: "BLE passkey (omitted)")
            try self.ensureSuccess(keyReply, context: "Setting the Bluetooth passkey")
            let pairingReply = try await self.request(PM5Command.bleSecurity, payload: PM5BLESecurity.pairing(true),
                                                      label: "Require Bluetooth pairing")
            try self.ensureSuccess(pairingReply, context: "Requiring Bluetooth pairing")
            self.bleDetails = try PM5BLESecurity(reply: pairingReply)
            self.bleRestartExpected = self.transport == .bluetooth
        }
        return true
    }

    @discardableResult
    func changeBLEPasskey(_ passkey: String) -> Bool {
        do { _ = try PM5BLESecurity.passkey(passkey) }
        catch { errorText = error.localizedDescription; return false }
        run("Changing Bluetooth passkey") {
            let reply = try await self.request(PM5Command.bleSecurity, payload: try PM5BLESecurity.passkey(passkey),
                                               label: "BLE passkey (omitted)")
            try self.ensureSuccess(reply, context: "Changing the Bluetooth passkey")
            self.bleDetails = try PM5BLESecurity(reply: reply)
        }
        return true
    }

    func disableBLEPairing() {
        run("Turning Bluetooth pairing off") {
            let reply = try await self.request(PM5Command.bleSecurity, payload: PM5BLESecurity.pairing(false),
                                               label: "Turn Bluetooth pairing off")
            try self.ensureSuccess(reply, context: "Turning Bluetooth pairing off")
            self.bleDetails = try PM5BLESecurity(reply: reply)
            self.bleRestartExpected = self.transport == .bluetooth
        }
    }


    var tagIO: PM5TagIO { makeTagIO() }

    private func makeTagIO(while mode: RadioMode? = nil) -> PM5TagIO {
        PM5TagIO(request: { command, payload, label, timeout in
            if let mode, self.radioMode != mode { throw CancellationError() }
            return try await self.request(command, payload: payload, label: label, timeout: timeout)
        }, progress: { progress in
            if mode == nil || self.radioMode == mode { self.progress = progress }
        })
    }

    func probeA() async throws -> ISO14443ATag? { try await tagIO.probeA() }
    func probeV() async throws -> PM5TypeVTag? { try await tagIO.probeV() }

    private func selectA() async throws -> ISO14443ATag {
        guard let tag = try await probeA() else { throw PM5FeatureError.invalidResponse("No ISO 14443-A tag found") }
        if tag.uid != lastTag?.uid { lastTagDetails = nil }
        lastTag = tag
        return tag
    }

    func selectType2() async throws -> ISO14443ATag {
        let tag = try await tagIO.selectType2()
        lastTagDetails = nil
        lastTag = tag
        return tag
    }

    func saveBackup(_ capture: PM5TagIO.Capture) async throws { try await saveDumpStrict(SavedDump(capture)) }

    func stopIdentify() { if isIdentifying { identifyStopRequested = true } }

    private func clearScanResults() {
        lastTag = nil
        lastTagDetails = nil
        lastTypeV = nil
        lastTypeVDetails = nil
        lastOtherCard = nil
        lastLFTag = nil
    }

    private func publishScan(_ match: ScanMatch) async {
        switch match {
        case .typeA(let tag):
            lastTag = tag
            log("ISO 14443-A tag, ATQA \(tag.atqa), SAK \(tag.sak)")
        case .typeV(let tag):
            lastTypeV = tag
            log("ISO 15693 tag, DSFID \(String(format: "%02X", tag.dsfid))")
        case .other(let card):
            lastOtherCard = card
            tagFoundCount += 1
            log("Detected \(card.family.name) card")
            return
        }
        tagFoundCount += 1
        let epoch = connectionEpoch
        let details = await scanTagDetails(for: match)
        guard connectionEpoch == epoch, !Task.isCancelled, !disconnectRequested,
              !isIdentifying || !identifyStopRequested else { return }
        switch match {
        case .typeA: lastTagDetails = details
        case .typeV: lastTypeVDetails = details
        case .other: break
        }
    }

    func identifyUntilFound() {
        run("Looking for a tag", requireRF: true, dropField: true) {
            guard let capabilities = self.capabilities else { return }
            self.clearScanResults()
            self.identifyStopRequested = false
            self.isIdentifying = true
            let epoch = self.connectionEpoch
            defer { if self.connectionEpoch == epoch { self.isIdentifying = false } }
            let deadline = ContinuousClock.now + .seconds(60)
            while ContinuousClock.now < deadline {
                try Task.checkCancellation()
                guard !self.identifyStopRequested else { return }
                let match = try await self.probeScanProtocols(capabilities)
                guard !self.identifyStopRequested else { return }
                if let match {
                    await self.publishScan(match)
                    return
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            guard !self.identifyStopRequested else { return }
            throw PM5FeatureError.invalidResponse("No tag found in 60 seconds.")
        }
    }

    func scanISO14443A() {
        run("ISO 14443-A identification", requireRF: true) {
            self.lastTag = nil
            self.lastTagDetails = nil
            let tag = try await self.selectA()
            let epoch = self.connectionEpoch
            await self.publishScan(.typeA(tag))
            // The selection itself drops the field, but reading details can leave it on.
            guard self.connectionEpoch == epoch, self.isConnected, !self.disconnectRequested, !Task.isCancelled else { return }
            do { try await self.sendControl(PM5Command.hfDropField) }
            catch {
                guard self.connectionEpoch == epoch else { return }
                self.errorText = "RF field shutdown could not be sent: \(error.localizedDescription)"
                self.invalidateCommandStream()
            }
        }
    }

    func readMifareClassic(customKey: String, keyType: PM5MifareClassic.KeyType) {
        run("Reading MIFARE Classic memory", requireRF: true, dropField: true) {
            guard customKey.utf8.count == 12, let key = try? PM5Hex.decode(customKey), key.count == 6 else {
                throw PM5FeatureError.invalidLength
            }
            let tag = try await self.selectA()
            guard let sak = UInt8(tag.sak, radix: 16), let size = PM5MifareClassic.Size(sak: sak) else {
                throw PM5FeatureError.invalidResponse("This tag does not report a MIFARE Classic SAK")
            }
            try await self.restrictTagTraces()
            let capture = try await self.tagIO.readClassic(tag, size: size, key: key, keyType: keyType)
            try await self.publishAndSave(SavedDump(capture), records: [])
        }
    }

    func publishAndSave(_ dump: SavedDump, records: [PM5NDEFRecord]) async throws {
        // A failed storage snapshot must not discard the only copy of the capture.
        publish(dump: dump, ndefRecords: records)
        do { try await saveDumpStrict(dump, ndefRecords: records) }
        catch {
            publish(dump: dump, ndefRecords: records)
            throw error
        }
    }

    func decodeType2(_ capture: PM5TagIO.Capture) -> [PM5NDEFRecord] {
        do { return try PM5NDEF.parseType2(capture.bytes.dropFirst(16)) }
        catch {
            log("Raw memory retained; NDEF decode: \(error.localizedDescription)")
            return []
        }
    }

    func readType2Dump() {
        run("Reading NFC Type 2 memory", requireRF: true, dropField: true) {
            let capture = try await self.tagIO.readType2(self.selectType2())
            let records = self.decodeType2(capture)
            try await self.publishAndSave(SavedDump(capture), records: records)
            self.log("Read Type 2: \(capture.bytes.count) bytes, \(records.count) NDEF records")
        }
    }

    func restrictTagTraces() async throws {
        requiresFreshTrace = true
        traceLength = 0
        if recoveryDocument.sessionOnlyTraces != true {
            try await updateRecovery { try await $0.restrictDeviceTraces() }
        }
    }

    func writeType2Page(page: Int, contents: String) {
        run("Write and verify NFC Type 2 page", requireRF: true, dropField: true) {
            guard (4...225).contains(page) else { throw PM5FeatureError.memoryAccessDenied }
            let data = try PM5Hex.decode(contents)
            guard data.count == 4 else { throw PM5FeatureError.invalidLength }
            let result = try await self.tagIO.writeType2Page(page, data: data, tag: self.selectType2(), backup: self.saveBackup)
            self.log(result == .written ? "Verified Type 2 page \(page)"
                     : "User page \(page) already contains requested bytes; no write performed")
        }
    }

    private func inventoryV() async throws -> PM5TypeVTag {
        guard let tag = try await probeV() else { throw PM5FeatureError.invalidResponse("No ISO 15693 tag found") }
        if tag.uid != lastTypeV?.uid { lastTypeVDetails = nil }
        lastTypeV = tag
        return tag
    }

    func scanISO15693() {
        run("ISO 15693 inventory", requireRF: true, dropField: true) {
            self.lastTypeV = nil
            self.lastTypeVDetails = nil
            let tag = try await self.inventoryV()
            await self.publishScan(.typeV(tag))
        }
    }

    func readTypeVDump() {
        run("Reading ISO 15693 memory", requireRF: true, dropField: true) {
            let capture = try await self.tagIO.readTypeV(self.inventoryV())
            try await self.publishAndSave(SavedDump(capture), records: [])
            self.log("ISO15693 memory read complete (\(capture.bytes.count) bytes)")
        }
    }

    func writeTypeVBlock(block: Int, contents: String) {
        run("Write and verify ISO 15693 block", requireRF: true, dropField: true) {
            let data = try PM5Hex.decode(contents)
            let result = try await self.tagIO.writeTypeVBlock(block, data: data, tag: self.inventoryV(), backup: self.saveBackup)
            self.log(result == .written ? "Verified ISO15693 block \(block)"
                     : "Block \(block) already contains requested bytes; no write performed")
        }
    }

    var isUsingLinkTag: Bool { linkTagOperation && (radioMode == .hfEmulation || radioMode == .stopping) }

    func startRadio(_ mode: RadioMode, command: UInt16, payload: Data = Data(), linkTag: Bool = false,
                    prepare: (() async throws -> Void)? = nil) {
        guard canUseRF else { errorText = compatibilityMessage; return }
        guard !isBusy && !session.hasPending && radioMode == .none else { errorText = "Device is busy"; return }
        guard capabilities?.supports(command) == true else {
            errorText = "This firmware does not include the requested RF feature."; return
        }
        loadedEmulatorImage = nil
        linkTagOperation = linkTag
        radioMode = mode
        radioGeneration = UUID()
        deviceTraceIsHFA = mode != .lfWatch
        traceLength = 0
        isBusy = true
        isStartingRF = true
        progress = "Starting \(mode.rawValue)…"
        let epoch = connectionEpoch
        operationTask = Task {
            defer { if self.connectionEpoch == epoch { self.isStartingRF = false } }
            var sendingStart = false
            do {
                guard self.appIsActive, !self.disconnectRequested, self.radioMode == mode else { return }
                if let prepare {
                    try await prepare()
                    guard self.connectionEpoch == epoch, self.radioMode == mode,
                          self.appIsActive, !self.disconnectRequested else { return }
                }
                try await self.persistRFIntent()
                try Task.checkCancellation()
                guard self.connectionEpoch == epoch, self.isConnected, self.appIsActive,
                      !self.disconnectRequested, self.radioMode == mode else { return }
                sendingStart = true
                try await self.sendControl(command, payload: payload)
                guard self.connectionEpoch == epoch, self.radioMode == mode else { return }
                if mode == .hfSniff { self.requiresFreshTrace = false }
                self.progress = "\(mode.rawValue) · press Stop to end"
                self.log("Sent \(mode.rawValue) start command; RF behavior requires device validation")
            } catch {
                guard self.connectionEpoch == epoch else { return }
                if sendingStart {
                    self.errorText = "RF start failed: \(error.localizedDescription)"
                    self.session.invalidate(error)
                    return
                }
                // An acknowledged preflight refusal never started RF. STOP or
                // lifecycle cleanup may already own the operation slot.
                guard self.radioMode == mode, !self.disconnectRequested else { return }
                self.errorText = "RF start failed: \(error.localizedDescription)"
                self.radioMode = .none
                self.isBusy = false
                self.progress = ""
                self.operationTask = nil
            }
        }
    }

    func startLFWatch(_ format: PM5LFFormat = .em410x) {
        guard radioMode == .none else { errorText = "Stop the current operation first"; return }
        startRadio(.lfWatch, command: format.command)
        if radioMode == .lfWatch {
            lastLFTag = nil
            lfFormat = format
        }
    }

    func startHFSniff() {
        guard !isBusy else { errorText = "Stop the current operation first"; return }
        cancelTraceProcessing()
        traceRecords = []
        traceAnalysis = []
        traceBytes = nil
        traceLength = 0
        startRadio(.hfSniff, command: PM5Command.hf14aSniff, payload: Data([0]))
    }

    private func writeEmulatorChunk(_ chunk: Data) async throws {
        let reply = try await request(PM5EmulatorImage.memset, payload: chunk, label: "Write emulator memory")
        try ensureSuccess(reply, context: "Writing emulator memory")
        guard reply.payload.isEmpty else { throw PM5FeatureError.invalidResponse("Unexpected emulator write reply") }
    }

    private func clearManualEmulatorMemory() async throws {
        // An explicit UID does not stop the simulator serving old data. The
        // pinned firmware's CLEAR flag zeros all 8 KiB before writing block 0.
        guard capabilities?.emulatorBytes == PM5EmulatorImage.maximumBytes else {
            throw PM5FeatureError.invalidResponse("Cannot verify this PM5's emulator memory size.")
        }
        var clear = PM5EmulatorImage.memgetPayload(block: 0, count: 1)
        clear.append(contentsOf: [1, 0, 0, 0, 0])
        try await writeEmulatorChunk(clear)
        for offset in stride(from: 0, to: PM5EmulatorImage.maximumBytes, by: 512) {
            guard radioMode == .hfEmulation else { throw CancellationError() }
            let payload = PM5EmulatorImage.memgetPayload(block: UInt16(offset / 4), count: 128)
            let reply = try await request(PM5EmulatorImage.memget, payload: payload, label: "Verify blank emulator memory")
            try ensureSuccess(reply, context: "Verifying blank emulator memory")
            guard reply.payload.count == 512, reply.payload.allSatisfy({ $0 == 0 }) else {
                throw PM5FeatureError.invalidResponse("PM5 emulator memory is not verified blank. Emulation was not started.")
            }
        }
    }

    func loadEmulatorImage(_ dump: SavedDump) {
        run("Loading emulator image", requireRF: true, dropField: true) {
            guard dump.family == "NFC Type 2" else {
                throw PM5FeatureError.invalidResponse("This record cannot be loaded into the emulator.")
            }
            try await self.loadPreparedEmulatorImage(PM5EmulatorImage.type2(dump: dump.bytes), name: dump.name)
        }
    }

    func loadPreparedEmulatorImage(_ image: PM5EmulatorImage.Image, name: String) async throws {
        guard let caps = capabilities else {
            throw PM5FeatureError.invalidResponse("The image exceeds the PM5 emulator memory size.")
        }
        let mode = radioMode
        try await makeTagIO(while: mode).loadEmulator(image, emulatorBytes: caps.emulatorBytes)
        if mode == .none { loadedEmulatorImage = LoadedEmulatorImage(name: name, tagType: image.tagType) }
    }

    func startLoadedEmulation() {
        guard let image = loadedEmulatorImage else { errorText = "Load a Type 2 test image from the Vault first."; return }
        do {
            let payload = try PM5Emulation.hf14aFromEmulatorMemory(tagType: image.tagType)
            startRadio(.hfEmulation, command: PM5Command.hf14aSimulate, payload: payload)
        } catch { errorText = error.localizedDescription }
    }

    func startHFEmulation(tagType: UInt8, uid: String) {
        do {
            let bytes = try PM5Hex.decode(uid)
            let payload = try PM5Emulation.hf14a(tagType: tagType, uid: bytes)
            startRadio(.hfEmulation, command: PM5Command.hf14aSimulate, payload: payload) {
                self.progress = "Clearing and verifying PM5 emulator memory…"
                try await self.clearManualEmulatorMemory()
            }
        } catch { errorText = error.localizedDescription }
    }

    func stopLongOperation() {
        guard !isLifecycleTransitioning else { return }
        if tuning.isRunning { stopTuning(); return }
        if inventory.isRunning { inventory.stop(); return }
        if isIdentifying { stopIdentify(); return }
        // A failed Stop stays in .stopping but allows another Stop attempt.
        guard radioMode != .none, radioMode != .stopping || stopFailed else { return }
        let previous = radioMode.rawValue
        let context = currentRFContext
        let epoch = connectionEpoch
        let starting = operationTask
        radioMode = .stopping
        progress = "Stopping RF activity and verifying device response…"
        log("Requesting stop for \(previous)")
        operationTask = Task {
            // A user can press Stop before the start frame is fully written.
            // Wait for that bounded send, then enqueue BREAK_LOOP in order.
            if let starting { await starting.value }
            guard self.connectionEpoch == epoch, self.isConnected else { return }
            let marker = self.recoveryDocument.rfToken(for: context)
            do {
                try await self.sendControl(PM5Command.breakLoop)
                try await self.sendControl(PM5Command.hfDropField)
                let pong = try await self.request(PM5Wire.Command.ping, label: "Confirm stop", timeout: 12,
                                                  allowDuringShutdown: true)
                try self.ensureSuccess(pong, context: "Confirm stop")
                try await self.confirmRecovery(context: context, token: marker)
                guard self.connectionEpoch == epoch else { return }
                self.rfShutdownUnconfirmed = !self.recoveryDocument.rfContexts.isEmpty
                self.needsRFRecovery = self.rfShutdownUnconfirmed
                self.rfLifecycleMessage = self.recoveryMessageAfterConfirmation()
                self.stopFailed = false
                self.radioMode = .none
                self.isBusy = false
                self.progress = ""
                self.operationTask = nil
                self.log("Stop and field-off sent; PM5 answered a fresh ping challenge")
            } catch {
                guard self.connectionEpoch == epoch else { return }
                self.stopFailed = true
                self.progress = "Stop failed — press Stop again or disconnect PM5"
                self.errorText = "Stop failed: \(error.localizedDescription) Press Stop again or disconnect the PM5."
            }
        }
    }

    func downloadTrace() {
        guard !requiresFreshTrace else {
            errorText = "Start a new RF capture before downloading a trace."
            return
        }
        run("Downloading RF trace", requireRF: true, startsRF: false) {
            self.cancelTraceProcessing()
            let generation = self.traceGeneration
            let epoch = self.connectionEpoch
            let count = self.traceLength
            guard count > 0, count <= PM5Trace.maximumCaptureBytes,
                  count <= (self.capabilities?.bigBufferBytes ?? 0) else {
                throw PM5FeatureError.invalidResponse("Run Status after stopping a capture to discover the trace length")
            }
            let token = UUID()
            self.downloadToken = token
            self.downloadBuffer = try PM5ChunkBuffer(byteCount: count)
            defer {
                if self.downloadToken == token {
                    self.downloadBuffer = nil
                    self.downloadToken = nil
                }
            }
            let reply = try await self.request(PM5Command.downloadBigBuf,
                                               payload: PM5Trace.request(count: UInt32(count)),
                                               label: "Download \(count) trace bytes", timeout: 120)
            let receipt = try PM5DownloadReceipt(reply: reply, requestedBytes: count)
            guard receipt.reportedTraceLength == count else {
                self.traceLength = 0
                throw PM5FeatureError.invalidResponse("Trace length changed during transfer. Read Status and download again.")
            }
            self.log("PM5 confirmed \(receipt.bytesSent) transferred bytes; trace length \(receipt.reportedTraceLength)")
            guard let buffer = self.downloadBuffer else { throw PM5FeatureError.invalidLength }
            let bytes = try buffer.completed()
            // Transfer ownership ends before persistence can suspend this task.
            self.downloadBuffer = nil
            self.downloadToken = nil
            let asHFA = self.deviceTraceIsHFA
            do {
                let result = try await self.processTrace(bytes, asHFA: asHFA, generation: generation)
                try Task.checkCancellation()
                guard self.traceGeneration == generation, self.connectionEpoch == epoch else { return }
                // Publish before persisting: a vault failure must not discard
                // the only in-memory copy of the capture.
                self.publishTrace(bytes, result: result)
                try await self.saveDumpStrict(SavedDump(name: "RF-Trace-\(Int(Date().timeIntervalSince1970))", family: "RF trace",
                    uid: "N/A", bytes: bytes,
                    notes: "\(result.records.count) frames; " + (asHFA ? "HF-A capture; carrier tick timing" : "protocol unknown; timing units depend on protocol")))
                guard self.traceGeneration == generation, self.connectionEpoch == epoch else { return }
                self.log("Captured \(result.records.count) decoded frames, \(bytes.count) raw bytes")
            } catch is CancellationError {
                return
            }
        }
    }

    /// Imported BigBuf records carry no protocol identifier; interpretation is explicit.
    @discardableResult
    func analyzeTraceAsHFA(_ item: SavedDump? = nil) -> Task<Void, Never>? {
        guard !isBusy else { errorText = "Stop the current operation before opening a trace."; return nil }
        let bytes = item?.bytes ?? traceBytes ?? Data()
        guard !bytes.isEmpty else { errorText = "Trace analysis failed: \(PM5FeatureError.invalidLength.localizedDescription)"; return nil }
        cancelTraceProcessing()
        let generation = traceGeneration
        let epoch = connectionEpoch
        isTraceProcessing = true
        let task = Task {
            defer {
                if self.traceGeneration == generation { self.traceProcessingTask = nil }
            }
            do {
                let result = try await self.processTrace(bytes, asHFA: true, generation: generation)
                try Task.checkCancellation()
                guard self.traceGeneration == generation, self.connectionEpoch == epoch else { return }
                guard !result.records.isEmpty else { throw PM5FeatureError.invalidResponse("This file has no trace records.") }
                self.publishTrace(bytes, result: result)
                self.log("Interpreting \(result.records.count) trace records as HF-A by user selection")
            } catch {
                guard !Task.isCancelled, self.traceGeneration == generation, self.connectionEpoch == epoch,
                      !(error is CancellationError) else { return }
                self.errorText = "Trace analysis failed: \(error.localizedDescription)"
            }
        }
        traceProcessingTask = task
        return task
    }

    func cancelTraceProcessing() {
        traceGeneration = UUID()
        traceProcessingTask?.cancel()
        traceProcessingTask = nil
        traceWorkerTask?.cancel()
        traceWorkerTask = nil
        isTraceProcessing = false
    }

    func waitForTraceProcessing() async { await traceProcessingTask?.value }

    private func processTrace(_ bytes: Data, asHFA: Bool, generation: UUID) async throws -> PM5ProcessedTrace {
        guard traceGeneration == generation else { throw CancellationError() }
        let processor = traceProcessor
        let worker = Task { try await processor.process(bytes, asHFA: asHFA) }
        traceWorkerTask = worker
        isTraceProcessing = true
        defer {
            if traceGeneration == generation {
                traceWorkerTask = nil
                isTraceProcessing = false
            }
        }
        do {
            let result = try await withTaskCancellationHandler(operation: { try await worker.value },
                                                               onCancel: { worker.cancel() })
            try Task.checkCancellation()
            guard traceGeneration == generation else { throw CancellationError() }
            return result
        } catch {
            if Task.isCancelled || traceGeneration != generation { throw CancellationError() }
            throw error
        }
    }

    private func publishTrace(_ bytes: Data, result: PM5ProcessedTrace) {
        traceBytes = bytes
        traceRecords = result.records
        traceAnalysis = result.analysis
        traceIsHFA = result.isHFA
    }

    func saveLastTag() {
        guard let lastTag else { return }
        persistTag(SavedTag(tag: lastTag))
    }

    func saveLastTypeV() {
        guard let lastTypeV else { return }
        persistTag(SavedTag(uid: lastTypeV.uid, label: "ISO 15693"))
    }

    func saveLastLF() {
        guard let tag = lastLFTag else { return }
        persistTag(SavedTag(uid: tag.id, label: tag.format.label))
    }

    private func persistTag(_ tag: SavedTag) {
        enqueueVaultOperation {
            do {
                self.applyVaultSnapshot(try await self.vault.addTag(tag))
                self.log("Saved tag locally")
            } catch { self.presentStorageFailure(error, prefix: "Tag save failed") }
        }
    }

    /// Backup completion is a barrier: disk commit must succeed before any
    /// destructive command, and a reconnect during IO must never inherit it.
    private func saveDumpStrict(_ dump: SavedDump, ndefRecords: [PM5NDEFRecord] = []) async throws {
        let epoch = connectionEpoch
        do {
            let snapshot = try await vault.addDump(dump)
            if applyVaultSnapshot(snapshot), savedDumps.contains(where: { $0.id == dump.id }) {
                publish(dump: dump, ndefRecords: ndefRecords)
            }
        } catch {
            if let failure = error as? PM5VaultStorage.Failure { applyVaultSnapshot(failure.snapshot) }
            throw error
        }
        try Task.checkCancellation()
        guard connectionEpoch == epoch, isConnected else { throw PM5CommandSession.SessionError.disconnected }
        guard !disconnectRequested else { throw CancellationError() }
    }

    func publish(dump: SavedDump, ndefRecords: [PM5NDEFRecord]) {
        memoryPresentation = MemoryPresentation(dump: dump, ndefRecords: ndefRecords)
    }

    func importDump(from url: URL) {
        guard !isBusy else { errorText = "Wait for the current device operation to finish."; return }
        enqueueVaultOperation {
            do {
                let result = try await self.vault.importDump(from: url)
                if self.applyVaultSnapshot(result.snapshot) {
                    self.memoryPresentation = MemoryPresentation(dump: result.dump, ndefRecords: [])
                }
                self.log("Imported \(result.dump.bytes.count)-byte file")
            } catch { self.presentStorageFailure(error, prefix: "Import failed") }
        }
    }

    func exportDump(_ dump: SavedDump, json: Bool) async throws -> Data {
        try await vault.exportDump(dump, json: json)
    }

    func deleteTags(at offsets: IndexSet) {
        guard !isBusy else { errorText = "Wait for the current device operation before deleting tags."; return }
        let ids = Set(offsets.compactMap { savedTags.indices.contains($0) ? savedTags[$0].id : nil })
        guard !ids.isEmpty else { return }
        enqueueVaultOperation {
            do { self.applyVaultSnapshot(try await self.vault.deleteTags(ids: ids)) }
            catch { self.presentStorageFailure(error, prefix: "Tag delete failed") }
        }
    }

    func deleteDumps(at offsets: IndexSet) {
        guard !isBusy else { errorText = "Wait for the current device operation before deleting backups."; return }
        let ids = Set(offsets.compactMap { savedDumps.indices.contains($0) ? savedDumps[$0].id : nil })
        guard !ids.isEmpty else { return }
        enqueueVaultOperation {
            do { self.applyVaultSnapshot(try await self.vault.deleteDumps(ids: ids)) }
            catch { self.presentStorageFailure(error, prefix: "Dump delete failed") }
        }
    }

    private func receive(_ bytes: Data) {
        for reply in decoder.append(bytes) {
            if (PM5Wire.Command.debugPrintString...PM5Wire.Command.debugPrintBytes).contains(reply.command) {
                handleDebug(reply)
                continue
            }
            if reply.command == PM5Command.downloadedBigBuf {
                if downloadBuffer != nil {
                    do {
                        // Mutate the unique assembler in place; copying it out
                        // would copy both full-sized backing buffers per chunk.
                        try downloadBuffer?.ingest(reply)
                        if let received = downloadBuffer?.bytesReceived, let count = downloadBuffer?.count {
                            progress = "Downloaded \(received)/\(count) bytes"
                        }
                    } catch { session.invalidate(error) }
                }
                continue
            }
            if session.receive(reply) {
                log("← 0x\(String(format: "%04X", reply.command)) (status \(reply.status), \(reply.payload.count) bytes)")
            } else if handleRadioCompletion(reply) {
                continue
            } else {
                log("Unsolicited response 0x\(String(format: "%04X", reply.command)) (\(reply.payload.count) bytes)")
            }
        }
    }

    private func handleRadioCompletion(_ reply: PM5Reply) -> Bool {
        let completedMode = radioMode
        let expected: UInt16
        switch radioMode {
        case .lfWatch: expected = lfFormat.command
        case .hfSniff: expected = PM5Command.hf14aSniff
        // Pinned firmware responds to HF-A simulation using MIFARE_SIMULATE.
        case .hfEmulation: expected = 0x0610
        default: return false
        }
        guard reply.command == expected, reply.payload.isEmpty else { return false }
        let id = radioGeneration
        let epoch = connectionEpoch
        let starting = operationTask
        Task {
            if let starting { await starting.value }
            guard self.connectionEpoch == epoch, self.radioGeneration == id,
                  self.radioMode == completedMode else { return }
            self.radioGeneration = UUID()
            self.radioMode = .none
            self.stopFailed = false
            self.isBusy = false
            self.progress = ""
            self.operationTask = nil
            self.log("RF operation completed (status \(reply.status))")
            if reply.status != 0 && reply.status != -5 {
                self.errorText = "PM5 RF operation failed (status \(reply.status))."
            }
        }
        return true
    }

    private func handleDebug(_ reply: PM5Reply) {
        guard session.pendingCommand != PM5MifareClassic.readSector, let value = reply.debugText else { return }
        if lfCopyFormat != nil {
            noteLFCopyDebugLine(value)
            return
        }
        // The PM5 ends its own monitor when its button is pressed.
        if reply.command == lfCopyFormat?.command, reply.payload.isEmpty { lfCopyEnded = true }
        if radioMode == .lfWatch, let tag = PM5LFTagParser.tag(value, format: lfFormat) {
            if tag.id != lastLFID {
                lastLFTag = tag
                tagFoundCount += 1
                log("Detected \(tag.format.name) test tag")
            }
            return
        }
        if !requiresFreshTrace, session.pendingCommand == PM5Wire.Command.status,
           let size = PM5Trace.reportedLength(in: value, maximumBufferBytes: capabilities?.bigBufferBytes ?? 0) {
            traceLength = size
        }
        log(value)
    }

    func log(_ message: String) {
        let safeMessage = PM5LogRedactor.sanitize(message)
        diagnosticLogger.info("\(safeMessage, privacy: .public)")
        let clock = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        logs.append("\(clock)  \(safeMessage)")
        if logs.count > Self.maximumLogLines { logs.removeFirst(logs.count - Self.maximumLogLines) }
    }
}
