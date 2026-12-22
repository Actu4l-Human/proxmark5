import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PM5InventoryView: View {
    @ObservedObject var model: PM5ViewModel

    var body: some View {
        PM5Card(title: "Field inventory") {
            NavigationLink {
                PM5InventoryWorkspace(model: model)
            } label: {
                Label("Inventory and Find", systemImage: "tray.full")
            }
            .buttonStyle(.bordered)
            .accessibilityIdentifier("inventory.open")
            Text("Scan HF-A and NFC-V tags, or find a UID saved in the Vault.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

@MainActor
private struct PM5InventoryWorkspace: View {
    @ObservedObject var model: PM5ViewModel
    @State private var targetTagID: UUID?
    @State private var feedback = true
    @State private var confirmingExport = false
    @State private var exporting = false
    @State private var document: PM5InventoryCSVDocument?
    @State private var exportFailed = false
    private var inventory: PM5InventoryState { model.inventory }

    var body: some View {
        PM5Page {
            PM5Card(title: "Scan the field") {
                Text("Present one tag at a time. Scanning continues across tabs for up to 60 seconds. Use Stop on any tab. Scans never resume automatically.")
                    .font(.caption).foregroundStyle(.secondary)
                if inventory.isRunning {
                    Button("Stop scanning", role: .destructive) { inventory.stop() }
                        .buttonStyle(.borderedProminent)
                        .disabled(inventory.stopRequested)
                        .accessibilityIdentifier("inventory.stop")
                    if inventory.stopRequested {
                        Text("Stopping after the current read…").font(.caption)
                    }
                } else {
                    Button { model.startInventory() } label: {
                        Label("Start inventory", systemImage: "antenna.radiowaves.left.and.right")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.inventoryBlocker() != nil)
                    .accessibilityIdentifier("inventory.start")
                    if let blocker = model.inventoryBlocker() {
                        Text(blocker).font(.caption).foregroundStyle(.secondary)
                    }
                    Toggle("Haptic feedback", isOn: $feedback)
                    Text("A tag counts as a new presentation after two empty reads in its protocol.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }

            if !inventory.isRunning { finder }

            if let session = inventory.currentSession {
                PM5InventoryResults(model: model, session: session, live: inventory.isRunning)
                    .id(session.id)
            }
            history
        }
        .navigationTitle("Field inventory")
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: inventory.presentationFeedback) { _, _ in feedback }
        .sensoryFeedback(.success, trigger: inventory.matchFeedback) { _, _ in feedback }
        .task { if !inventory.hasLoadedHistory { await inventory.loadHistory() } }
    }

    private var finder: some View {
        let eligible = model.tagVaultError == nil ? model.savedTags.filter { PM5InventoryKey(savedTag: $0) != nil } : []
        let selected = eligible.first { $0.id == targetTagID }
        let target = selected.flatMap { PM5InventoryKey(savedTag: $0) }
        return PM5Card(title: "Find a saved UID") {
            if let error = model.tagVaultError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            } else if eligible.isEmpty {
                Text("Save an HF-A or NFC-V tag in the Vault to use Find.").font(.caption).foregroundStyle(.secondary)
            } else {
                NavigationLink {
                    PM5InventoryTargetPicker(tags: eligible, selection: $targetTagID)
                } label: {
                    Text(selected?.label ?? "Choose a saved tag…")
                }
                .accessibilityIdentifier("inventory.target")
                Button {
                    if let target { model.startInventory(target: target) }
                } label: {
                    Label("Find selected UID", systemImage: "scope")
                }
                .buttonStyle(.bordered)
                .disabled(target == nil || model.inventoryBlocker(target: target) != nil)
                .accessibilityIdentifier("inventory.find")
                if let target, let blocker = model.inventoryBlocker(target: target), model.inventoryBlocker() == nil {
                    Text(blocker).font(.caption).foregroundStyle(.secondary)
                }
                Text("Find stops on an exact UID and protocol match. A match does not authenticate a tag.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var history: some View {
        PM5Card(title: "Scan history") {
            if inventory.isHistoryBusy { ProgressView("Updating scan history…") }
            if let error = inventory.historyError {
                PM5WarningText(error)
                Button("Retry scan history") { Task { await inventory.loadHistory() } }
                    .buttonStyle(.bordered)
                    .disabled(inventory.isRunning || inventory.isHistoryBusy)
            }
            if inventory.history.isEmpty && inventory.hasLoadedHistory && inventory.historyError == nil {
                Text("No saved scans yet.").font(.caption).foregroundStyle(.secondary)
            }
            if !inventory.history.isEmpty {
                Button("Export all scans as CSV…") { confirmingExport = true }
                    .disabled(inventory.isHistoryBusy || inventory.isRunning)
                    .confirmationDialog("Export all saved scans?", isPresented: $confirmingExport, titleVisibility: .visible) {
                        Button("Choose export destination") {
                            document = PM5InventoryCSVDocument(data: PM5InventorySession.csv(sessions: inventory.history))
                            exporting = true
                        }
                    } message: {
                        Text("The CSV contains tag UIDs and timestamps. Choose a trusted local location to keep them on this device.")
                    }
            }
            ForEach(inventory.history.filter { $0.id != inventory.currentSession?.id }) { session in
                NavigationLink {
                    PM5InventoryHistoryDetail(model: model, id: session.id)
                } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.startedAt, format: .dateTime.month().day().hour().minute())
                        Text("\(session.observations.count) unique UIDs")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .disabled(inventory.isRunning)
            }
            Text("On this device only: the latest \(PM5InventoryHistory.maximumSessions) scans with completed reads.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.commaSeparatedText],
                      defaultFilename: "pm5-inventory-history.csv", onCompletion: { result in
            document = nil
            if case .failure = result { exportFailed = true }
        }, onCancellation: { document = nil })
        .alert("Scan history could not be exported.", isPresented: $exportFailed) { Button("OK") {} }
    }
}

@MainActor
private struct PM5InventoryTargetPicker: View {
    @Environment(\.dismiss) private var dismiss
    let tags: [SavedTag]
    @Binding var selection: UUID?
    @State private var query = ""

    var body: some View {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = tags.filter {
            search.isEmpty || $0.label.localizedCaseInsensitiveContains(search)
                || $0.uid.localizedCaseInsensitiveContains(search)
        }
        List {
            if matches.isEmpty { Text("No matching saved tags.").foregroundStyle(.secondary) }
            ForEach(matches) { tag in
                Button {
                    selection = tag.id
                    dismiss()
                } label: {
                    VStack(alignment: .leading) {
                        Text(tag.label)
                        Text(tag.uid).font(.caption.monospaced()).foregroundStyle(.secondary)
                        if let family = tag.scanFamily {
                            Text(family.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityAddTraits(tag.id == selection ? .isSelected : [])
            }
        }
        .searchable(text: $query, prompt: "Label or UID")
        .navigationTitle("Choose a saved tag")
    }
}

@MainActor
private struct PM5InventoryHistoryDetail: View {
    @ObservedObject var model: PM5ViewModel
    let id: UUID

    var body: some View {
        PM5Page {
            if let session = model.inventory.history.first(where: { $0.id == id }) {
                PM5InventoryResults(model: model, session: session, live: false)
            } else {
                Text("This scan is no longer in history.").foregroundStyle(.secondary)
            }
        }
        .navigationTitle("Saved scan")
        .navigationBarTitleDisplayMode(.inline)
    }
}
