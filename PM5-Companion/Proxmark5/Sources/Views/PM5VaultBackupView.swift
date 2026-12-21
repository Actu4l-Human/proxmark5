import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PM5VaultBackupView: View {
    @ObservedObject var model: PM5ViewModel
    @Environment(\.scenePhase) private var scenePhase

    private enum Action {
        case export, restore(URL)

        var isExport: Bool {
            if case .export = self { return true }
            return false
        }
    }

    @State private var action: Action?
    @State private var password = ""
    @State private var confirmation = ""
    @State private var status: String?
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var document: PM5TransferDocument?
    @State private var work: Task<Void, Never>?

    private var blocked: Bool {
        model.isBusy || model.isVaultBusy || model.isLifecycleTransitioning || model.isRecoveryWorkflowBusy
            || model.radioMode != .none || model.vaultNeedsRecovery
    }

    var body: some View {
        Section("Encrypted vault backup") {
            Text("Back up tags, memory dumps, and their annotations. Keep the passphrase safe; it cannot be recovered.")
                .font(.caption).foregroundStyle(.secondary)

            if let action {
                passwordEntry(for: action)
            } else {
                Button { begin(.export) } label: {
                    Label("Export encrypted backup…", systemImage: "lock.doc")
                }
                .accessibilityIdentifier("vault.backup.export")
                .disabled(blocked || work != nil)

                Button { showingImporter = true } label: {
                    Label("Restore encrypted backup…", systemImage: "square.and.arrow.down")
                }
                .accessibilityIdentifier("vault.backup.restore")
                .disabled(blocked || work != nil)
            }

            if work != nil { ProgressView("Processing encrypted backup…") }
            if let status {
                Text(status).font(.caption)
                    .accessibilityIdentifier("vault.backup.status")
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): if !blocked { begin(.restore(url)) }
            case .failure: status = "The backup file could not be opened."
            }
        }
        .fileExporter(isPresented: $showingExporter, document: document,
                      contentType: .data, defaultFilename: "PM5-Vault.pm5vault") { result in
            document = nil
            switch result {
            case .success: status = "Encrypted backup saved."
            case .failure: status = "The encrypted backup could not be saved."
            }
        }
        .onChange(of: blocked) { _, blocked in if blocked { clearEntry() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background { resetForExit() }
            else if phase == .inactive { clearEntry() }
        }
        .onDisappear { resetForExit() }
    }

    @ViewBuilder
    private func passwordEntry(for action: Action) -> some View {
        SecureField("Backup passphrase", text: $password)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .privacySensitive()
            .accessibilityIdentifier("vault.backup.passphrase")
        if action.isExport {
            SecureField("Confirm passphrase", text: $confirmation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .privacySensitive()
            Text("Use a unique passphrase of at least 12 characters and up to 1,024 UTF-8 bytes.")
                .font(.caption).foregroundStyle(.secondary)
        } else {
            Text("Restore adds missing records. Conflicts are skipped; existing records and the backup are unchanged.")
                .font(.caption).foregroundStyle(.secondary)
        }
        Button(action.isExport ? "Create encrypted backup" : "Merge backup into vault") { submit(action) }
            .disabled(blocked || work != nil || !validEntry(for: action))
        Button("Cancel", role: .cancel) { clearEntry() }
    }

    private func validEntry(for action: Action) -> Bool {
        guard !password.isEmpty, password.utf8.count <= PM5VaultBackup.maximumPasswordBytes else { return false }
        return !action.isExport || (password.count >= PM5VaultBackup.minimumPasswordLength
                                    && !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    && password.utf8.elementsEqual(confirmation.utf8))
    }

    private func begin(_ action: Action) {
        clearEntry()
        status = nil
        self.action = action
    }

    private func clearEntry() {
        password = ""
        confirmation = ""
        action = nil
    }

    private func resetForExit() {
        clearEntry()
        work?.cancel()
        showingImporter = false
        showingExporter = false
        document = nil
    }

    private func submit(_ action: Action) {
        guard scenePhase == .active, !blocked, work == nil, validEntry(for: action) else { return }
        let passphrase = password
        clearEntry()
        work = Task {
            defer { work = nil }
            switch action {
            case .export:
                do {
                    let bytes = try await model.vault.exportVaultBackup(password: passphrase)
                    try Task.checkCancellation()
                    guard scenePhase == .active, !blocked else { return }
                    document = PM5TransferDocument(data: bytes)
                    showingExporter = true
                } catch is CancellationError {
                    return
                } catch {
                    if !Task.isCancelled { status = error.localizedDescription }
                }
            case .restore(let url):
                var summary: PM5VaultBackup.RestoreSummary?
                let succeeded = await model.restoreVault { vault in
                    let result = try await vault.restoreVaultBackup(from: url, password: passphrase)
                    summary = result.summary
                    return result.snapshot
                }
                if succeeded, !Task.isCancelled { status = summary?.message }
            }
        }
    }
}
