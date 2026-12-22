import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PM5MemoryView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var authorized = false
    @State private var classicKey = ""
    @State private var classicKeyType = PM5MifareClassic.KeyType.a
    @State private var type2Page = "4"
    @State private var type2Bytes = "00000000"
    @State private var typeVBlock = "0"
    @State private var typeVBytes = "00000000"
    @State private var showWriteConfirm = false
    @State private var writingV = false
    @State private var draft = PM5TagDraft()
    @State private var confirmation: Confirmation?
    @Environment(\.scenePhase) private var scenePhase

    private struct Confirmation: Identifiable {
        let id = UUID()
        let target: PM5ViewModel.Type2Target
        let content: PM5NDEFContent?
    }
    private var type2InputValid: Bool {
        (4...225).contains(Int(type2Page) ?? -1) && type2Bytes.count == 8 && type2Bytes.allSatisfy(\.isHexDigit)
    }
    private var typeVInputValid: Bool {
        (Int(typeVBlock) ?? -1) >= 0 && !typeVBytes.isEmpty && typeVBytes.allSatisfy(\.isHexDigit)
    }
    private var available: Bool { model.canUseRF && !model.isBusy }
    var body: some View {
        PM5Page {
            PM5Card(title: "Read and save tag memory") {
                Text("Read a compatible, unprotected memory tag and save its raw bytes to your iPhone's offline vault.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button { model.readType2Dump() } label: {
                    Label("Read NFC Type 2 (Ultralight / NTAG)", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.borderedProminent).disabled(!available)
                DisclosureGroup("Read MIFARE Classic (known keys)") {
                    Picker("Key type", selection: $classicKeyType) {
                        Text("Key A").tag(PM5MifareClassic.KeyType.a)
                        Text("Key B").tag(PM5MifareClassic.KeyType.b)
                    }.pickerStyle(.segmented)
                    SecureField("Known key (12 hex digits)", text: $classicKey)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                        .textFieldStyle(.roundedBorder)
                    Text("Keep one test card in place. Companion checks its identity between sectors, but individual replies contain no UID. The key is sent to the PM5 over your trusted link and omitted from the dump.")
                        .font(.caption).foregroundStyle(.secondary)
                    Button("Read Classic sectors") {
                        model.readMifareClassic(customKey: classicKey, keyType: classicKeyType)
                        classicKey = ""
                    }
                    .disabled(!available || classicKey.utf8.count != 12 || !classicKey.allSatisfy(\.isHexDigit))
                }
                .onDisappear { classicKey = "" }
                Button { model.readTypeVDump() } label: {
                    Label("Read ISO 15693 (NFC-V)", systemImage: "square.and.arrow.down")
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.buttonStyle(.bordered).disabled(!available)
                PM5BusyLine(model: model)
            }

            if let dump = model.latestDump {
                PM5Card(title: "Latest memory image") {
                    Text(dump.name).font(.headline)
                    Text("\(dump.family) · \(dump.bytes.count) bytes · UID \(dump.uid)")
                        .font(.caption).foregroundStyle(.secondary)
                    Text(PM5Hex.encode(dump.bytes.prefix(128)))
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    if dump.bytes.count > 128 {
                        Text("Showing the first 128 bytes. Open the inspector for the full snapshot.")
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    NavigationLink {
                        PM5MemoryInspectorView(model: model, snapshot: dump)
                    } label: {
                        Label("Inspect latest memory", systemImage: "magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("memory.inspect.latest")
                    if !model.ndefRecords.isEmpty {
                        Divider()
                        Text("Decoded NDEF records").font(.subheadline.weight(.bold))
                        ForEach(model.ndefRecords) { record in
                            VStack(alignment: .leading) {
                                Text(record.type).font(.caption.weight(.bold))
                                Text(record.value).font(.subheadline).textSelection(.enabled)
                            }
                        }
                    }
                }
            }

            PM5Card(title: "Write a tag") {
                Text("Place one NTAG213, NTAG215 or NTAG216 on the PM5. Keep it in place while you check, write or lock it.")
                    .font(.caption).foregroundStyle(.secondary)
                PM5TagFormView(draft: $draft)
                    .disabled(!available)
                Toggle("I own this tag or have explicit permission to write it", isOn: $authorized)
                    .font(.subheadline)
                Button("Write to Tag…", systemImage: "square.and.pencil") {
                    guard let content = draft.content else { return }
                    model.checkType2Target { confirmation = Confirmation(target: $0, content: content) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!available || !authorized || draft.content == nil)
                Button("Lock Tag for Good…", systemImage: "lock") {
                    model.checkType2Target { confirmation = Confirmation(target: $0, content: nil) }
                }
                .buttonStyle(.bordered)
                .disabled(!available)
                if let notice = model.tagWriteNotice {
                    Label(notice, systemImage: "checkmark.circle")
                        .font(.caption).accessibilityAddTraits(.updatesFrequently)
                }
            }

            PM5Card(title: "Raw tag memory") {
                DisclosureGroup("Write raw bytes") { rawWrites }
            }
        }
        .sheet(item: $confirmation) { pending in
            if let content = pending.content {
                PM5Type2Confirmation(model: model, target: pending.target, title: "Check the tag", actionTitle: "Write to Tag",
                                     consent: "I own this tag or have explicit permission to write it") {
                    Text("This replaces the current message. The original memory is saved to the Vault first.")
                    Text("Content").font(.headline)
                    Text(Self.preview(content)).textSelection(.enabled)
                } confirm: {
                    model.writeType2NDEF(content, confirmedTarget: pending.target)
                    draft.password = ""
                }
            } else {
                PM5Type2Confirmation(model: model, target: pending.target, title: "Lock tag for good", actionTitle: "Lock Tag for Good",
                                     consent: "I own this tag or have permission to lock it, and understand nobody can undo this.") {
                    PM5WarningText("Nobody can undo this, including the owner. Phones can still read the tag, but nobody can write to it.")
                } confirm: { model.lockType2ForGood(confirmedTarget: pending.target) }
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .background { confirmation = nil } }
        .confirmationDialog("Confirm irreversible tag write", isPresented: $showWriteConfirm,
                            titleVisibility: .visible) {
            Button("Write these exact bytes", role: .destructive) {
                if writingV {
                    if let index = Int(typeVBlock) { model.writeTypeVBlock(block: index, contents: typeVBytes) }
                    else { Task { @MainActor in model.errorText = "Enter a numeric ISO15693 block" } }
                } else {
                    if let index = Int(type2Page) { model.writeType2Page(page: index, contents: type2Bytes) }
                    else { Task { @MainActor in model.errorText = "Enter a numeric NFC Type 2 page" } }
                }
            }
        } message: {
            Text(writingV ? "ISO15693 block \(typeVBlock): \(typeVBytes)" : "Type 2 page \(type2Page): \(type2Bytes)")
        }
    }

    private static func preview(_ content: PM5NDEFContent) -> String {
        switch content {
        case .uri(let value), .text(let value): return value
        case .wifi(let network): return "Wi-Fi network “\(network.name)”"
        }
    }

    private var rawWrites: some View {
        VStack(alignment: .leading, spacing: 8) {
            PM5WarningText("Writes can permanently alter a tag. Check the tag family, page or block number, and exact bytes.")
            if !authorized {
                Text("Confirm ownership in Write a tag first.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 7) {
                Text("NFC Type 2 · 4-byte user page").font(.subheadline.weight(.semibold))
                TextField("Page (4–225)", text: $type2Page)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                TextField("4 bytes (8 hex digits)", text: $type2Bytes)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button(role: .destructive) { writingV = false; showWriteConfirm = true } label: {
                    Label("Write Type 2 page + verify", systemImage: "square.and.pencil")
                }.disabled(!available || !authorized || !type2InputValid)
            }
            Divider()
            VStack(alignment: .leading, spacing: 7) {
                Text("ISO 15693 · user block").font(.subheadline.weight(.semibold))
                TextField("Block", text: $typeVBlock)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                TextField("Block hex bytes", text: $typeVBytes)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Button(role: .destructive) { writingV = true; showWriteConfirm = true } label: {
                    Label("Write ISO15693 block + verify", systemImage: "square.and.pencil")
                }.disabled(!available || !authorized || !typeVInputValid)
            }
            Text("Pages above 15 require an NTAG213, NTAG215 or NTAG216 with matching capacity and unlocked user pages. UID, lock/OTP, configuration and password pages are blocked. Writes are read back and compared.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private let tracePageSize = 50

@MainActor
struct PM5AdvancedView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var tracePage = 0
    @State private var emulatedUID = "11223344"
    @State private var tagType = 1
    @State private var confirmingManualStart = false
    @State private var linkDraft = PM5TagDraft()
    @State private var authorized = false
    private var available: Bool { model.canUseRF && !model.isBusy }

    var body: some View {
        PM5Page {
            PM5Card(title: "RF field operation") {
                HStack {
                    Text("PM5 radio").font(.subheadline)
                    Spacer()
                    Text(model.radioMode.rawValue)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(model.radioMode == .none ? Color.secondary : Color.orange)
                }
                if model.radioMode != .none {
                    Button(role: .destructive) { model.stopLongOperation() } label: {
                        Label("STOP active radio operation", systemImage: "stop.circle.fill")
                            .frame(maxWidth: .infinity)
                    }.buttonStyle(.borderedProminent)
                     .disabled(model.sessionStatus.stop != .available)
                }
                PM5BusyLine(model: model)
            }

            PM5Card(title: "Use the PM5 as a tag") {
                Text("Start replaces the PM5’s emulator memory. It uses a new random ID each time.")
                    .font(.caption).foregroundStyle(.secondary)
                PM5TagFormView(draft: $linkDraft)
                    .disabled(!available)
                if model.isUsingLinkTag {
                    if model.radioMode == .hfEmulation && !model.isStartingRF {
                        Text("Touch a phone to the PM5. Press Stop when you’re done.")
                    }
                    Button(role: .destructive, action: model.stopLongOperation) {
                        Label(model.sessionStatus.stop == .stopping ? "Stopping…" : "Stop", systemImage: "stop.circle")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(model.sessionStatus.stop != .available)
                } else {
                    Button("Start", systemImage: "play.fill") {
                        guard let content = linkDraft.content else { return }
                        model.startLinkTag(content)
                        linkDraft.password = ""
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!available || linkDraft.content == nil)
                }
            }

            PM5Card(title: "ISO14443-A software emulation") {
                Text("Manual emulation clears PM5 emulator memory first. To use a verified NTAG213, NTAG215 or NTAG216 image from the Vault, start the loaded image instead.")
                    .font(.caption).foregroundStyle(.secondary)
                Picker("Test tag type", selection: $tagType) {
                    Text("MIFARE Classic 1K").tag(1)
                    Text("MIFARE Ultralight").tag(2)
                    Text("MIFARE DESFire basic").tag(3)
                    Text("ISO14443-4").tag(4)
                    Text("Ultralight EV1 / NTAG215").tag(7)
                    Text("MIFARE Classic 4K").tag(8)
                }
                TextField("UID (8, 14, or 20 hex digits)", text: $emulatedUID)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                Toggle("Use only with my own test equipment / authorization", isOn: $authorized)
                    .font(.subheadline)
                    .accessibilityIdentifier("emulation.authorized")
                Button { confirmingManualStart = true } label: {
                    Label("Start manual emulation", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityIdentifier("emulation.manual")
                .disabled(!available || !authorized)
                .confirmationDialog("Clear PM5 emulator memory?", isPresented: $confirmingManualStart,
                                    titleVisibility: .visible) {
                    Button("Clear memory and start", role: .destructive) {
                        model.startHFEmulation(tagType: UInt8(tagType), uid: emulatedUID)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes any image on the PM5, even if startup fails. Vault copies are unchanged. Emulation starts only after the cleared memory is verified.")
                }
                if let image = model.loadedEmulatorImage {
                    Text("Verified image: \(image.name)")
                        .font(.subheadline).textSelection(.enabled)
                }
                Button("Start emulation from loaded image") { model.startLoadedEmulation() }
                    .buttonStyle(.bordered)
                    .disabled(!available || !authorized || model.loadedEmulatorImage == nil)
                Text("This is PM5 firmware tag simulation, not iPhone NFC card emulation. Press Stop to end.")
                    .font(.caption2).foregroundStyle(.secondary)
            }

            PM5Card(title: "HF trace capture and decoding") {
                Text("Observe authorized ISO14443-A RF activity, then download raw BigBuf records and inspect time-stamped frames.")
                    .font(.caption).foregroundStyle(.secondary)
                if model.radioMode == .hfSniff {
                    Button(role: .destructive) { model.stopLongOperation() } label: {
                        Label("Stop sniffer", systemImage: "stop.fill")
                    }.buttonStyle(.borderedProminent)
                } else {
                    Button { model.startHFSniff() } label: {
                        Label("Capture RF activity", systemImage: "record.circle")
                    }.buttonStyle(.bordered).disabled(!available)
                }
                HStack {
                    Button("Read trace size") { model.readStatus() }
                        .disabled(!available || model.requiresFreshTrace)
                    Button("Download trace") { model.downloadTrace() }
                        .disabled(!available || model.requiresFreshTrace || model.traceLength < 1)
                }.buttonStyle(.bordered)
                if model.requiresFreshTrace {
                    Text("For privacy, start a new capture before reading or downloading a device trace.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.isTraceProcessing {
                    ProgressView("Processing trace…")
                    Button("Cancel trace processing") { model.cancelTraceProcessing() }
                }
                Text("Reported trace length: \(model.traceLength) bytes · Decoded records: \(model.traceRecords.count)")
                    .font(.caption).foregroundStyle(.secondary)
                if !model.traceRecords.isEmpty {
                    let count = model.traceRecords.count
                    let first = tracePage * tracePageSize < count ? tracePage * tracePageSize : 0
                    let last = min(count, first + tracePageSize)
                    ForEach(model.traceRecords[first..<last]) { frame in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(frame.fromTag ? "TAG →" : "READER →") timestamp \(frame.timestamp) · duration \(frame.duration) (raw)")
                                .font(.caption2.weight(.semibold))
                            if model.traceAnalysis.indices.contains(frame.id) {
                                let analysis = model.traceAnalysis[frame.id]
                                Text("\(analysis.annotation) · \(analysis.crcA.rawValue)")
                                    .font(.caption.weight(.medium))
                                Text("Duration \(analysis.durationIsSaturated ? "≥" : "")\(String(format: "%.2f", analysis.durationMicroseconds)) µs · parity \(String(analysis.parityHex.prefix(32)))")
                                    .font(.caption2).foregroundStyle(.secondary)
                                if let gap = analysis.gapMicroseconds {
                                    Text("Gap from previous frame: \(String(format: "%.2f", gap)) µs")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                            }
                            Text(PM5Hex.encode(frame.frame.prefix(128)))
                                .font(.system(.caption2, design: .monospaced))
                                .textSelection(.enabled)
                            if frame.frame.count > 128 {
                                Text("\(frame.frame.count) bytes; showing the first 128.").font(.caption2)
                            }
                        }
                        Divider()
                    }
                    HStack {
                        Button("Previous") { tracePage -= 1 }.disabled(first == 0)
                        Spacer()
                        Text("Frames \(first + 1)–\(last) of \(count)").font(.caption).monospacedDigit()
                        Spacer()
                        Button("Next") { tracePage += 1 }.disabled(last == count)
                    }
                    Text("Trace files contain no protocol ID. HF-A interpretation uses 13.56 MHz carrier cycles; other protocols use different timing. Unknown and protected frames remain unclassified.")
                        .font(.caption2).foregroundStyle(.secondary)
                    if model.traceAnalysis.isEmpty {
                        Button("Interpret this capture as HF-A") { model.analyzeTraceAsHFA() }
                            .disabled(model.isBusy)
                    }
                }
            }
            .onChange(of: model.traceRecords.count) { tracePage = 0 }

            Text("Prototype protocol implementation. RF write, trace and emulation code has not yet been validated on your physical BWM. Confirm it on your own test tags before relying on it.")
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// Generic portable document used for binary images and structured archive exports.
struct PM5TransferDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data, .json] }
    var data: Data
    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let bytes = configuration.file.regularFileContents else { throw PM5FeatureError.invalidLength }
        data = bytes
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

@MainActor
struct PM5VaultView: View {
    private enum Destination: Hashable { case editTag(UUID), editDump(UUID), inspect(UUID) }

    @ObservedObject var model: PM5ViewModel
    @State private var showingVaultRecovery = false
    @State private var showingImporter = false
    @State private var showingExporter = false
    @State private var exportDoc: PM5TransferDocument?
    @State private var exportName = "pm5-dump.bin"
    @State private var exportFormat: UTType = .data
    @State private var isPreparingExport = false
    @State private var pendingDumpDelete: Set<UUID>?
    @State private var pendingEmulatorLoad: UUID?
    @State private var query = ""
    @State private var collectionFilter: PM5VaultCollection.Filter = .all
    @State private var destination: Destination?

    nonisolated static func vaultMatches(query: String, fields: [String]) -> Bool {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if term.isEmpty || fields.contains(where: { $0.localizedCaseInsensitiveContains(term) }) { return true }
        func compact(_ text: String) -> String { text.filter { $0 != " " && $0 != ":" && $0 != "-" } }
        let normalized = compact(term)
        return !normalized.isEmpty && fields.contains { compact($0).localizedCaseInsensitiveContains(normalized) }
    }

    static func sourceOffsets(_ offsets: IndexSet, visible: [UUID], all: [UUID]) -> IndexSet {
        IndexSet(offsets.compactMap { index in
            visible.indices.contains(index) ? all.firstIndex(of: visible[index]) : nil
        })
    }

    private var filesDisabled: Bool { model.isBusy || model.radioMode != .none || model.isVaultBusy }

    var body: some View {
        let filtered = collectionFilter != .all || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let tags = collectionFilter.tags(in: model.savedTags, matching: query)
        let dumps = collectionFilter.dumps(in: model.savedDumps, matching: query)
        let tagCount = filtered ? "\(tags.count) of \(model.savedTags.count)" : "\(tags.count)"
        let dumpCount = filtered ? "\(dumps.count) of \(model.savedDumps.count)" : "\(dumps.count)"
        List {
            if let message = model.vaultRecoveryMessage {
                Section("Vault unavailable") {
                    Text(message).font(.caption).foregroundStyle(.secondary)
                        .accessibilityIdentifier("vault.error")
                    Button("Recover damaged vault…") { showingVaultRecovery = true }
                        .accessibilityIdentifier("vault.recover")
                        .disabled(filesDisabled)
                    Text("Existing files are preserved. Retry after unlocking your iPhone or resolving the storage problem.")
                        .font(.caption)
                    Button("Retry loading vaults") { model.retryVaultLoad() }
                        .disabled(filesDisabled)
                }
            }
            if model.isVaultBusy { Section { ProgressView("Processing vault files…") } }
            storageSection
            if filtered && tags.isEmpty && dumps.isEmpty {
                Section {
                    Text("No matches.")
                    Button("Clear filters") { collectionFilter = .all; query = "" }
                }
            }
            Section("Tag identifiers · \(tagCount)") {
                if !filtered && tags.isEmpty && model.tagVaultError == nil {
                    Text("Scan and save a tag from the Scan tab.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(tags) { tag in
                    VStack(alignment: .leading, spacing: 5) {
                        Text(tag.label).font(.headline)
                        Text(tag.uid).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        if let family = tag.scanFamily {
                            Text(family.rawValue).font(.caption).foregroundStyle(.secondary)
                        }
                        Text(PM5VaultCollection.date(tag.timestamp))
                            .font(.caption2).foregroundStyle(.secondary)
                        annotations(collection: tag.collection, notes: tag.notes, hasPhoto: tag.photoJPEG != nil)
                        Button("Edit tag", systemImage: "pencil") { destination = .editTag(tag.id) }
                            .buttonStyle(.borderless)
                            .accessibilityIdentifier("vault.edit")
                    }
                    .padding(.vertical, 4)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("vault.tag.\(tag.id.uuidString)")
                }
                .onDelete { offsets in
                    guard !filesDisabled else { return }
                    let source = Self.sourceOffsets(offsets, visible: tags.map(\.id), all: model.savedTags.map(\.id))
                    model.deleteTags(at: source)
                }
                .deleteDisabled(filesDisabled)
            }
            Section("Memory / RF artifacts · \(dumpCount)") {
                if !filtered && dumps.isEmpty && model.dumpVaultError == nil {
                    Text("Read NFC Type 2 / ISO15693 memory or download an RF trace.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(dumps) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        Text(item.name).font(.headline)
                        Text("\(item.family) · \(item.uid) · \(item.bytes.count) bytes")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(PM5VaultCollection.date(item.createdAt))
                            .font(.caption2).foregroundStyle(.secondary)
                        annotations(collection: item.collection, notes: item.notes, hasPhoto: item.photoJPEG != nil)
                        VStack(alignment: .leading, spacing: 8) {
                            Button("Inspect memory", systemImage: "magnifyingglass") { destination = .inspect(item.id) }
                                .accessibilityIdentifier("vault.inspect")
                            Button("Edit snapshot", systemImage: "pencil") { destination = .editDump(item.id) }
                                .accessibilityIdentifier("vault.edit")
                            if item.family == "NFC Type 2" {
                                Button("Load into PM5 emulator") { pendingEmulatorLoad = item.id }
                                    .disabled(filesDisabled || !model.canUseRF)
                            }
                            if item.family == "RF trace" || item.family == "Imported binary" {
                                Button("Analyze as HF-A trace") { model.analyzeTraceAsHFA(item) }
                                    .disabled(model.isBusy)
                            }
                        }
                        .buttonStyle(.borderless)
                        exportButtons(item)
                    }
                    .padding(.vertical, 6)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("vault.dump.\(item.id.uuidString)")
                }
                .onDelete { visibleOffsets in
                    guard !filesDisabled else { return }
                    let offsets = Self.sourceOffsets(visibleOffsets, visible: dumps.map(\.id),
                                                     all: model.savedDumps.map(\.id))
                    // A pre-write backup may be the only copy of original pages;
                    // require explicit confirmation before deleting one.
                    let touchesBackup = offsets.contains { index in
                        model.savedDumps.indices.contains(index)
                            && model.savedDumps[index].family.lowercased().contains("backup")
                    }
                    if touchesBackup { pendingDumpDelete = Set(offsets.map { model.savedDumps[$0].id }) }
                    else { model.deleteDumps(at: offsets) }
                }
                .deleteDisabled(filesDisabled)
            }
            PM5VaultBackupView(model: model)
            Section { PM5PrivacySettingsView(model: model) }
        }
        .searchable(text: $query, prompt: "Name, UID, family, collection or notes")
        .navigationDestination(item: $destination) { destination in
            destinationView(destination)
        }
        .confirmationDialog("Replace PM5 emulator memory?", isPresented: Binding(
            get: { pendingEmulatorLoad != nil }, set: { if !$0 { pendingEmulatorLoad = nil } }
        ), presenting: pendingEmulatorLoad) { id in
            Button("Load test image", role: .destructive) {
                if let dump = model.savedDumps.first(where: { $0.id == id }) { model.loadEmulatorImage(dump) }
            }
        } message: { _ in
            Text("Load only your own test data. This replaces the current emulator image with a new test UID and verifies it. Start it separately in Advanced before another RF operation.")
        }
        .confirmationDialog("Delete this pre-write backup?",
                            isPresented: Binding(get: { pendingDumpDelete != nil },
                                                 set: { if !$0 { pendingDumpDelete = nil } }),
                            titleVisibility: .visible) {
            Button("Delete backup", role: .destructive) {
                if !filesDisabled, let ids = pendingDumpDelete {
                    model.deleteDumps(at: IndexSet(model.savedDumps.indices.filter { ids.contains(model.savedDumps[$0].id) }))
                }
                pendingDumpDelete = nil
            }
            Button("Cancel", role: .cancel) { pendingDumpDelete = nil }
        } message: {
            Text("Pre-write backups preserve a tag's original bytes before a guarded write. This copy cannot be recovered after deletion.")
        }
        .sheet(isPresented: $showingVaultRecovery) { PM5VaultRecoveryView(model: model) }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data, .json]) { result in
            switch result {
            case .success(let url): model.importDump(from: url)
            case .failure(let error): Task { @MainActor in model.errorText = "File import canceled or failed: \(error.localizedDescription)" }
            }
        }
        .fileExporter(isPresented: $showingExporter,
                      document: exportDoc, contentTypes: [exportFormat],
                      defaultFilename: exportName) { result in
            Task { @MainActor in
                exportDoc = nil
                if case .failure(let error) = result { model.errorText = "Export failed: \(error.localizedDescription)" }
            }
        } onCancellation: {
            Task { @MainActor in exportDoc = nil }
        }
    }

    private var storageSection: some View {
        let tags = model.savedTags
        let dumps = model.savedDumps
        let memoryBytes = dumps.reduce(0) { $0 + $1.bytes.count }
        let photoBytes = tags.reduce(0) { $0 + ($1.photoJPEG?.count ?? 0) }
            + dumps.reduce(0) { $0 + ($1.photoJPEG?.count ?? 0) }
        return Section("Local vault") {
            LabeledContent("Memory and trace data", value: storageSize(memoryBytes))
            LabeledContent("Attached photos", value: storageSize(photoBytes))
            PM5VaultCollectionPicker(filter: $collectionFilter, names: PM5VaultCollection.names(tags: tags, dumps: dumps))
            Text("Stored locally with iOS file protection. Totals exclude vault metadata and unavailable records.")
                .font(.caption).foregroundStyle(.secondary)
            Button { showingImporter = true } label: {
                Label("Import .bin or .json", systemImage: "square.and.arrow.down")
            }
            .disabled(filesDisabled)
        }
    }

    private func storageSize(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(count), countStyle: .file)
    }

    @ViewBuilder
    private func annotations(collection: String?, notes: String?, hasPhoto: Bool) -> some View {
        if let collection, !collection.isEmpty {
            Label(collection, systemImage: "folder").font(.caption).foregroundStyle(.secondary)
        }
        if let notes, !notes.isEmpty {
            Text(notes).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }
        if hasPhoto {
            Label("Photo attached", systemImage: "photo").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func exportButtons(_ item: SavedDump) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { exportActions(item) }.fixedSize(horizontal: true, vertical: false)
            VStack(alignment: .leading) { exportActions(item) }
        }
        .buttonStyle(.bordered)
        .font(.caption)
        .disabled(isPreparingExport || filesDisabled)
    }

    @ViewBuilder
    private func exportActions(_ item: SavedDump) -> some View {
        Button("Export binary") { prepareExport(item, json: false) }
        Button("Export JSON") { prepareExport(item, json: true) }
    }

    @ViewBuilder
    private func destinationView(_ destination: Destination) -> some View {
        switch destination {
        case .editTag(let id):
            if let tag = model.savedTags.first(where: { $0.id == id }) {
                PM5VaultEditorView(model: model, record: .tag(tag))
            } else { unavailableRecord }
        case .editDump(let id):
            if let dump = model.savedDumps.first(where: { $0.id == id }) {
                PM5VaultEditorView(model: model, record: .dump(dump))
            } else { unavailableRecord }
        case .inspect(let id):
            if let dump = model.savedDumps.first(where: { $0.id == id }) {
                PM5MemoryInspectorView(model: model, snapshot: dump, canRestore: true)
            } else { unavailableRecord }
        }
    }

    private var unavailableRecord: some View {
        ContentUnavailableView("Record unavailable", systemImage: "archivebox",
                               description: Text("Return to the Vault and choose an available record."))
    }

    private func prepareExport(_ item: SavedDump, json: Bool) {
        guard !isPreparingExport, !filesDisabled else { return }
        isPreparingExport = true
        Task {
            defer { isPreparingExport = false }
            do {
                let bytes = try await model.exportDump(item, json: json)
                guard !filesDisabled else { return }
                exportDoc = PM5TransferDocument(data: bytes)
                let cleanName = item.name.replacingOccurrences(of: "/", with: "-")
                exportName = cleanName + (json ? ".json" : ".bin")
                exportFormat = json ? .json : .data
                showingExporter = true
            } catch { model.errorText = "Export failed: \(error.localizedDescription)" }
        }
    }
}
