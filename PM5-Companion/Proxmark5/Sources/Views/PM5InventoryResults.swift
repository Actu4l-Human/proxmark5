import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PM5InventoryResults: View {
    @ObservedObject var model: PM5ViewModel
    let session: PM5InventorySession
    let live: Bool
    @State private var selection: Set<PM5InventoryKey> = []
    @State private var confirmingDelete = false
    @State private var confirmingExport = false
    @State private var exporting = false
    @State private var document: PM5InventoryCSVDocument?
    @State private var exportError: String?
    @State private var compareVault = false

    var body: some View {
        let comparison = model.tagVaultError == nil && compareVault
            ? PM5InventoryComparison(session: session, tags: model.savedTags) : nil
        PM5Card(title: live ? "Scanning" : "Scan results") {
            Text(session.startedAt, format: .dateTime.month().day().hour().minute().second())
                .font(.caption).foregroundStyle(.secondary)
            Text(summary).accessibilityIdentifier("inventory.summary")
            if !live && !session.observations.isEmpty {
                Text("\(session.observations.count) unique UIDs").font(.subheadline)
            }
            if let target = session.target {
                Text("Target: \(target.family.rawValue) UID \(target.uid)").font(.caption)
            }
            if !live {
                Toggle("Compare with Vault", isOn: $compareVault).disabled(model.tagVaultError != nil)
                if model.tagVaultError != nil {
                    Text("The Vault must be available to compare or save tags.").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let comparison { comparisonSummary(comparison) }
            if !live && session.observations.isEmpty {
                Text("No UIDs read.").font(.caption).foregroundStyle(.secondary)
            }
            if !session.observations.isEmpty {
                Text("Protocol and manufacturer hints do not identify the exact tag or prove authenticity.")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(session.observations) { observation in
                    Divider()
                    PM5InventoryObservationRow(observation: observation, selectable: !live,
                                               isNew: comparison?.newKeys.contains(observation.id) == true,
                                               selection: $selection)
                }
            }
            if !live && !session.probedFamilies.isEmpty { actions }
        }
        .confirmationDialog(pendingSave ? "Clear this result?" : "Delete this scan?",
                            isPresented: $confirmingDelete, titleVisibility: .visible) {
            if pendingSave {
                Button("Clear result", role: .destructive) {
                    model.inventory.discardUnconfirmedSession(id: session.id)
                }
            } else {
                Button("Delete scan", role: .destructive) {
                    Task { await model.inventory.deleteSession(id: session.id) }
                }
            }
        } message: {
            if pendingSave {
                Text("This clears the result from the screen. A copy may still appear when scan history is available.")
            } else {
                Text("This removes the scan from this device. Vault tags and copies already exported are not deleted.")
            }
        }
        .confirmationDialog("Export this scan as CSV?", isPresented: $confirmingExport, titleVisibility: .visible) {
            Button("Choose export destination") {
                document = PM5InventoryCSVDocument(data: session.csv())
                exporting = true
            }
        } message: {
            Text("The CSV contains tag UIDs and timestamps. Choose a trusted local location to keep them on this device.")
        }
        .fileExporter(isPresented: $exporting, document: document, contentTypes: [.commaSeparatedText],
                      defaultFilename: "pm5-inventory.csv", onCompletion: { result in
            document = nil
            if case .failure = result { exportError = "The scan could not be exported." }
        }, onCancellation: { document = nil })
    }

    private var summary: String {
        if live {
            if session.observations.isEmpty { return "Waiting for a tag…" }
            return "\(session.observations.count) unique UIDs so far."
        }
        switch session.end {
        case .targetFound: return "Matching UID found."
        case .timeLimit: return session.target == nil ? "Time limit reached." : "No match before the time limit."
        case .capacity: return "Scan limit reached. Start another scan to continue."
        case .interrupted: return "Scan interrupted. Results may be incomplete."
        case .stopped, nil: return "Scan stopped."
        }
    }

    @ViewBuilder
    private func comparisonSummary(_ comparison: PM5InventoryComparison) -> some View {
        Text("\(comparison.newKeys.count) not in Vault · \(comparison.missing.count) saved UIDs not seen")
            .font(.subheadline).fontWeight(.semibold)
        if !comparison.missing.isEmpty {
            Text("Not seen means no matching UID was read in this scan, not that the tag is absent.")
                .font(.caption).foregroundStyle(.secondary)
            DisclosureGroup("Saved UIDs not seen") {
                ForEach(comparison.missing) { tag in
                    VStack(alignment: .leading) {
                        Text(tag.label)
                        Text(tag.uid).font(.caption.monospaced())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }
        }
    }

    private var pendingSave: Bool { session.id == model.inventory.unsavedSessionID }

    private var actions: some View {
        let canChange = !model.isBusy && !model.inventory.isRunning && !model.inventory.isHistoryBusy
        return VStack(alignment: .leading, spacing: 10) {
            if !session.observations.isEmpty {
                Button("Save selected to Vault") {
                    model.saveInventoryTags(session.observations.filter { selection.contains($0.id) }.map(\.savedTag))
                }
                .buttonStyle(.borderedProminent)
                .disabled(selection.isEmpty || !canChange || model.isVaultBusy || model.tagVaultError != nil)
                .accessibilityIdentifier("inventory.save")
                Button("Export scan as CSV…") {
                    exportError = nil
                    confirmingExport = true
                }
                .buttonStyle(.bordered)
                .disabled(!canChange)
                .accessibilityIdentifier("inventory.export")
            }
            if let exportError { PM5WarningText(exportError) }
            Button(pendingSave ? "Clear unconfirmed result…" : "Delete scan…", role: .destructive) {
                confirmingDelete = true
            }
            .disabled(!canChange)
            .accessibilityIdentifier("inventory.delete")
            if pendingSave && !model.inventory.isHistoryBusy {
                PM5WarningText("Saving this scan could not be confirmed.")
            }
        }
    }
}

private struct PM5InventoryObservationRow: View {
    let observation: PM5InventoryObservation
    let selectable: Bool
    let isNew: Bool
    @Binding var selection: Set<PM5InventoryKey>

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if selectable {
                Toggle(isOn: Binding(get: { selection.contains(observation.id) }, set: { selected in
                    if selected { selection.insert(observation.id) } else { selection.remove(observation.id) }
                })) { identity }
                .accessibilityHint("Select to save this observation to Vault")
            } else { identity }
            if let manufacturer = observation.sample.manufacturerHint {
                Text("UID prefix suggests \(manufacturer)").font(.caption)
            }
            if let hint { Text(hint).font(.caption) }
            if let dsfid = observation.sample.dsfid {
                Text("DSFID \(String(format: "%02X", dsfid))").font(.caption).foregroundStyle(.secondary)
            }
            Text("\(observation.readCount) reads · \(observation.presentationCount) presentations")
                .font(.caption).foregroundStyle(.secondary)
            Text("First seen \(observation.firstSeen, format: .dateTime.hour().minute().second())")
                .font(.caption).foregroundStyle(.secondary)
            Text("Last seen \(observation.lastSeen, format: .dateTime.hour().minute().second())")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var identity: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(observation.id.uid).font(.body.monospaced()).textSelection(.enabled)
            Text(isNew ? "\(observation.id.family.rawValue) · Not in Vault" : observation.id.family.rawValue)
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var hint: String? {
        switch observation.sample.protocolHint {
        case .type2Candidate: return "Possible NFC Forum Type 2 tag"
        case .classicCandidate: return "MIFARE Classic compatible SAK"
        case .isoDEPAdvertised: return "SAK advertises ISO-DEP support"
        case .iso15693: return "ISO 15693 inventory reply"
        case .unclassified: return nil
        }
    }
}

struct PM5InventoryCSVDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.commaSeparatedText] }
    let data: Data

    init(data: Data) { self.data = data }

    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PM5FeatureError.invalidLength }
        data = bytes
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
