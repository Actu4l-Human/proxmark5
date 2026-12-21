import Foundation
import Observation

@MainActor @Observable
final class PM5InventoryState {
    private let storage: PM5InventoryHistory
    private var accumulator: PM5InventoryAccumulator?
    @ObservationIgnored private var historyTask: Task<Void, Never>?
    private(set) var history: [PM5InventorySession] = []
    private(set) var historyError: String?
    private(set) var isHistoryBusy = false
    private(set) var hasLoadedHistory = false
    private(set) var unsavedSessionID: UUID?
    private(set) var isRunning = false
    private(set) var stopRequested = false
    private(set) var presentationFeedback = 0
    private(set) var matchFeedback = 0

    var currentSession: PM5InventorySession? { accumulator?.session }

    init(vault: PM5VaultStorage) {
        storage = PM5InventoryHistory(location: vault.inventoryLocation)
    }

    func loadHistory() async {
        if let historyTask { await historyTask.value; return }
        guard !isRunning else { return }
        let pending = currentSession.flatMap { $0.id == unsavedSessionID ? $0 : nil }
        beginHistoryOperation {
            self.history = try await self.storage.load()
            if let pending {
                self.history = try await self.storage.append(pending)
                self.unsavedSessionID = nil
            }
        }
        await historyTask?.value
    }

    func deleteSession(id: UUID) async {
        guard !isRunning, !isHistoryBusy else { return }
        beginHistoryOperation {
            self.history = try await self.storage.delete(id: id)
            if self.currentSession?.id == id { self.accumulator = nil }
        }
        await historyTask?.value
    }

    func discardUnconfirmedSession(id: UUID) {
        guard !isRunning, !isHistoryBusy, unsavedSessionID == id else { return }
        unsavedSessionID = nil
        accumulator = nil
    }

    func begin(_ scan: PM5InventoryAccumulator) {
        accumulator = scan
        stopRequested = false
        isRunning = true
    }

    /// Let the current single-slot request resolve before field-off. It is
    /// unsafe to cancel the waiter and send another command on the same link.
    func stop() {
        if isRunning { stopRequested = true }
    }

    func record(_ family: PM5InventoryFamily, _ sample: PM5InventorySample?, id: UUID) -> Bool {
        guard !stopRequested, isRunning, currentSession?.id == id else { return false }
        switch accumulator?.record(family, sample, at: Date()) {
        case .targetFound:
            matchFeedback &+= 1
            return true
        case .firstSeen, .returned:
            if currentSession?.target == nil { presentationFeedback &+= 1 }
        case nil: break
        }
        return false
    }

    func finish(id: UUID, end: PM5InventorySession.End) {
        guard isRunning, currentSession?.id == id else { return }
        accumulator?.finish(end, at: Date())
        isRunning = false
        stopRequested = false
        guard let session = currentSession, !session.probedFamilies.isEmpty else { return }
        unsavedSessionID = id
        beginHistoryOperation {
            self.history = try await self.storage.append(session)
            self.unsavedSessionID = nil
        }
    }

    private func beginHistoryOperation(_ work: @escaping () async throws -> Void) {
        isHistoryBusy = true
        historyTask = Task {
            do {
                try await work()
                historyError = nil
            } catch {
                historyError = "Scan history could not be loaded or confirmed. Retry to check its state."
            }
            hasLoadedHistory = true
            isHistoryBusy = false
            historyTask = nil
        }
    }
}

extension PM5InventoryFamily {
    var inventoryCommand: UInt16 {
        switch self {
        case .hfA: return PM5TypeA.reader
        case .nfcV: return PM5Command.hf15Command
        }
    }
}

extension PM5ViewModel {
    func inventoryBlocker(target: PM5InventoryKey? = nil) -> String? {
        if inventory.unsavedSessionID != nil && !inventory.isHistoryBusy {
            return "Retry saving or clear the unconfirmed result before starting a new scan."
        }
        if inventory.isHistoryBusy || !inventory.hasLoadedHistory {
            return "Wait for scan history to finish loading or saving."
        }
        if !canUseRF || isBusy || inventory.isRunning {
            return "Connect and wait for the PM5 to be ready for scanning."
        }
        if inventoryFamilies(target: target).isEmpty {
            return "This PM5 does not support the requested scan family."
        }
        return nil
    }

    func startInventory(target: PM5InventoryKey? = nil) {
        if let blocker = inventoryBlocker(target: target) { errorText = blocker; return }
        let families = inventoryFamilies(target: target)
        let scan = PM5InventoryAccumulator(families: families, target: target, startedAt: Date())
        let id = scan.session.id
        var end: PM5InventorySession.End = .interrupted
        let finish = { [inventory] in inventory.finish(id: id, end: end) }
        let started = run(target == nil ? "Finding tags" : "Finding saved UID",
                          requireRF: true, dropField: true, onFinish: finish) {
            let deadline = ContinuousClock.now + .seconds(60)
            while !self.inventory.stopRequested, ContinuousClock.now < deadline {
                for family in families {
                    try Task.checkCancellation()
                    if self.inventory.stopRequested { end = .stopped; return }
                    if ContinuousClock.now >= deadline { end = .timeLimit; return }
                    let sample = try await self.inventoryProbe(family)
                    try Task.checkCancellation()
                    if self.inventory.stopRequested { end = .stopped; return }
                    if self.inventory.record(family, sample, id: id) { end = .targetFound; return }
                    if self.inventory.currentSession?.observations.count == PM5InventorySession.maximumObservations {
                        end = .capacity
                        return
                    }
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            end = self.inventory.stopRequested ? .stopped : .timeLimit
        }
        if started { inventory.begin(scan) }
    }

    private func inventoryFamilies(target: PM5InventoryKey?) -> [PM5InventoryFamily] {
        let candidates = target.map { [$0.family] } ?? PM5InventoryFamily.allCases
        return candidates.filter { capabilities?.supports($0.inventoryCommand) == true }
    }

    private func inventoryProbe(_ family: PM5InventoryFamily) async throws -> PM5InventorySample? {
        switch family {
        case .hfA:
            guard let tag = try await probeA() else { return nil }
            guard let sample = PM5InventorySample(tag: tag) else { throw PM5FeatureError.invalidLength }
            return sample
        case .nfcV:
            guard let tag = try await probeV() else { return nil }
            guard let sample = PM5InventorySample(tag: tag) else { throw PM5FeatureError.invalidLength }
            return sample
        }
    }
}
