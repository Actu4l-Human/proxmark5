import SwiftUI
import UniformTypeIdentifiers

struct PM5JournalRecoveryView: View {
    @ObservedObject var model: PM5ViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var stoppedDevices = false
    @State private var document: PM5TransferDocument?
    @State private var exporting = false
    @State private var message = ""

    var body: some View {
        NavigationStack {
            Form {
                Text("Recover damaged recovery state")
                    .font(.headline)
                Text("Export originals up to 1 MiB for inspection; larger files are preserved whole in protected quarantine. Recovery creates an empty journal, so previous OTA verification and RF history will be unavailable. Every affected PM5 must be stopped or powered off first.")
                if let inspection = model.recoveryInspection {
                    if inspection.sourceMissing {
                        Text("The journal file is missing. There is no original to preserve.")
                    } else {
                        Text("Original file: \(inspection.byteCount) bytes")
                    }
                    Toggle("I have stopped or powered off all affected PM5 devices", isOn: $stoppedDevices)
                    Button(role: .destructive) {
                        Task { _ = await model.recoverDamagedJournal(physicalStopConfirmed: stoppedDevices) }
                    } label: {
                        Text(inspection.sourceMissing ? "Create empty recovery journal" : "Quarantine original and create recovery journal")
                    }
                    .disabled(!stoppedDevices || model.isRecoveryWorkflowBusy || model.isBusy
                              || model.isVaultBusy || model.isLifecycleTransitioning || model.recoveryInspection == nil)
                }
                Button("Export original evidence") {
                    message = ""
                    Task {
                        do {
                            document = PM5TransferDocument(data: try await model.exportRecoveryEvidence())
                            exporting = true
                        } catch { message = error.localizedDescription }
                    }
                }
                .disabled(model.isRecoveryWorkflowBusy)
                Text(model.recoveryWorkflowMessage).font(.caption)
                if !message.isEmpty { Text(message).foregroundStyle(.orange) }
                if model.isRecoveryWorkflowBusy { ProgressView() }
                Text("After recovery, reconnect to run Stop, field-off, and fresh protocol validation before device commands are enabled.").font(.caption)
            }
            .navigationTitle("Journal recovery")
            .interactiveDismissDisabled(model.isRecoveryWorkflowBusy)
            .toolbar { Button("Close") { dismiss() }.disabled(model.isRecoveryWorkflowBusy) }
            .task { await model.prepareDamagedRecovery() }
            .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                          defaultFilename: "pm5-recovery-evidence.bin") { result in
                if case .failure(let error) = result { message = error.localizedDescription }
            }
        }
    }
}
