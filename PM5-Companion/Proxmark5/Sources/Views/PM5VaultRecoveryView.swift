import SwiftUI
import UniformTypeIdentifiers

struct PM5VaultRecoveryView: View {
    @ObservedObject var model: PM5ViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind: PM5VaultStorage.VaultKind
    @State private var acknowledged = false
    @State private var document: PM5TransferDocument?
    @State private var exporting = false
    @State private var exportError = ""

    init(model: PM5ViewModel) {
        self.model = model
        _kind = State(initialValue: model.dumpVaultError != nil ? .dumps : .tags)
    }

    var body: some View {
        NavigationStack {
            Form {
                Picker("Vault", selection: $kind) {
                    Text("Memory and RF artifacts").tag(PM5VaultStorage.VaultKind.dumps)
                    Text("Tag identifiers").tag(PM5VaultStorage.VaultKind.tags)
                }
                .disabled(model.isVaultBusy)
                Text("Recovery preserves the original file in protected storage, then replaces only the selected vault with an empty vault. The other vault is kept. Export the original before continuing if you want a separate copy.")
                if let inspection = model.vaultInspection, inspection.kind == kind {
                    Text("Original file: \(inspection.byteCount) bytes")
                    Toggle("I understand the unavailable vault will be replaced with an empty vault", isOn: $acknowledged)
                        .accessibilityIdentifier("vault.recovery.acknowledge")
                    Button("Preserve original and reset vault", role: .destructive) {
                        Task { _ = await model.recoverVault(kind, acknowledgeLoss: acknowledged) }
                    }
                    .accessibilityIdentifier("vault.recovery.reset")
                    .disabled(!acknowledged || model.isVaultBusy || model.isBusy
                              || model.isRecoveryWorkflowBusy || model.isLifecycleTransitioning)
                }
                Button("Export original evidence") {
                    Task {
                        do {
                            document = PM5TransferDocument(data: try await model.exportVaultEvidence(kind))
                            exporting = true
                        } catch { exportError = error.localizedDescription }
                    }
                }
                .accessibilityIdentifier("vault.recovery.export")
                .disabled(model.isVaultBusy)
                Text(model.vaultRecoveryWorkflowMessage).font(.caption)
                if !exportError.isEmpty { Text(exportError).foregroundStyle(.orange) }
                if model.isVaultRecoveryBusy { ProgressView("Preserving vault data…") }
                Text("Evidence export supports files up to 16 MiB; larger originals stay preserved in quarantine. Protected or unreadable files must become readable before recovery. If replacement reports an error, reloading the vaults may reveal an empty vault; the preserved original remains available.").font(.caption)
            }
            .navigationTitle("Vault recovery")
            .interactiveDismissDisabled(model.isVaultRecoveryBusy || model.isVaultBusy)
            .toolbar { Button("Close") { dismiss() }.disabled(model.isVaultBusy) }
            .task(id: kind) {
                acknowledged = false
                await model.waitForVaultOperations()
                guard !Task.isCancelled else { return }
                await model.prepareVaultRecovery(kind)
            }
            .fileExporter(isPresented: $exporting, document: document, contentType: .data,
                          defaultFilename: "pm5-vault-evidence.bin") { result in
                if case .failure(let error) = result { exportError = error.localizedDescription }
            }
        }
    }
}
