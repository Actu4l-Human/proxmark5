import AppKit
import Observation
import PM5DesktopCore

@MainActor @Observable
final class BatchWorkbench {
    var fileName: String?
    var run: BatchRun?
    var hasConsent = false
    var isImporting = false
}

extension DesktopModel {
    func importBatch(_ url: URL) {
        guard !batch.isImporting, batch.run?.isRunning != true else { return }
        batch.isImporting = true
        Task {
            defer { batch.isImporting = false }
            do {
                let plan = try await Task.detached(priority: .userInitiated) { try BatchPlan.open(url) }.value
                batch.fileName = url.lastPathComponent
                batch.run = BatchRun(plan: plan)
                batch.hasConsent = false
            } catch {
                fail("Couldn’t open this spreadsheet", error)
            }
        }
    }

    var canRunBatch: Bool {
        batch.hasConsent && !batch.isImporting && activity == nil
            && session.state == .connected && session.operation == nil
    }

    func startBatch() {
        guard canRunBatch, let run = batch.run else { return }
        session.runBatch(run) { outcome in
            switch outcome {
            case .written: NSSound(named: "Glass")?.play()
            case .failed: NSSound(named: "Basso")?.play()
            case .skipped: break
            }
        }
    }

    func presentDemoBatchTag() { simulator?.presentNextBatchTag() }
}
