import PM5DesktopCore
import PM5Wire
import SwiftUI

@MainActor
struct TagsPage: View {
    @Bindable var model: DesktopModel
    @State private var format = PM5LFFormat.em410x
    @State private var key = ""
    @State private var keyType = PM5MifareClassic.KeyType.a
    @State private var sheet: Sheet?
    @State private var export = TextReport(text: "")
    @State private var isSaving = false

    private enum Sheet: Identifiable {
        case write, lock, copy, restore
        var id: Self { self }
    }

    private var session: PM5USBSession { model.session }
    private var isIdle: Bool { session.state == .connected && session.operation == nil }

    var body: some View {
        Group {
            ConnectionSection(model: model, purpose: "Find, read and write tags over USB.")
            if let copy = model.restoreRequest { restoreCard(copy) }
            if session.state == .connected {
                find
                if let tag = session.tag { details(tag) }
            }
            if let capture = session.capture { memory(capture) }
            librarySave
            LibraryFeedback(library: model.library)
        }
        .sheet(item: $sheet) { kind in
            if let tag = session.tag {
                switch kind {
                case .write: WriteSheet(uid: tag.uid) { session.write($0, toTag: tag.uid) }
                case .lock: LockSheet(uid: tag.uid) { session.lockForGood(tag.uid) }
                case .copy:
                    if case .lf(let fob) = tag { CopyFobSheet(fob: fob) { session.copyFob(fob) } }
                case .restore:
                    if let copy = model.restoreRequest {
                        RestoreSheet(copy: copy, uid: tag.uid) {
                            model.restoreRequest = nil
                            session.restore(.init(family: copy.family, bytes: copy.bytes, notes: copy.notes)!,
                                            fromUID: copy.uid, toTag: tag.uid)
                        }
                    }
                }
            }
        }
    }

    /// A copy chosen in the Library: find the tag it goes on, then confirm.
    private func restoreCard(_ copy: MemoryFile) -> some View {
        WorkbenchSection(title: "Write a saved copy to a tag") {
            DashboardFact(title: "Copy", value: "\(copy.name) · \(copy.createdAt.formatted(date: .abbreviated, time: .shortened))")
            if let records = copy.records { RecordList(records: records) }
            if let tag = session.tag, tag.isType2, isIdle {
                // One saved page belongs to one tag: it would overwrite a page of another tag's message.
                let isSinglePage = PM5Type2Saved(family: copy.family, bytes: copy.bytes, notes: copy.notes).map { if case .page = $0 { true } else { false } } ?? false
                HStack {
                    Button("Write to This Tag…") { sheet = .restore }.buttonStyle(.borderedProminent)
                        .disabled(isSinglePage && !PM5Type2Saved.isSameTag(copy.uid, tag.uid))
                    Button("Find Another Tag") { model.findTag() }
                }
                Text("UID \(tag.uid)").font(.callout.monospaced()).foregroundStyle(.secondary)
                if isSinglePage && !PM5Type2Saved.isSameTag(copy.uid, tag.uid) {
                    Caution("This copy is a single page, so it can only go back to the tag it was read from.")
                }
            } else {
                Text("Place the tag on the PM5, then find it. The copy’s content goes on it; the tag keeps its own UID.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            Button("Cancel") { model.cancelRestore() }
        }
    }

    // MARK: - Find

    private var find: some View {
        WorkbenchSection(title: "Find a tag") {
            if let operation = session.operation {
                OperationRow(operation: operation) { session.stop() }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NFC tags and cards")
                        Text("13.56 MHz: NTAG, Ultralight, MIFARE, DESFire, bank and transit cards, ISO 15693")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Find Tag") { model.findTag() }.buttonStyle(.borderedProminent)
                }
                Divider()
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Access fobs and cards")
                        Text("125 kHz: reports each one until you stop").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Picker("Format", selection: $format) {
                        ForEach(PM5LFFormat.allCases, id: \.self) { Text($0.name).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                    Button("Watch") { session.watch(format) }
                }
            }
        }
    }

    private func details(_ tag: PM5USBSession.Tag) -> some View {
        WorkbenchSection(title: tag.kind) {
            if case .other(let card) = tag {
                DashboardFact(title: "ID", value: card.id, monospaced: true)
                Text(card.family.note).font(.callout).foregroundStyle(.secondary)
            } else {
                DashboardFact(title: tag.isLF ? "ID" : "UID", value: tag.uid, monospaced: true)
            }
            if case .lf(let found) = tag, let detail = found.detail { DashboardFact(title: "Decoded", value: detail) }
            if case .typeA(let found) = tag { DashboardFact(title: "ATQA · SAK", value: "\(found.atqa) · \(found.sak)", monospaced: true) }
            if let details = session.tagDetails, tag.isType2 || tag.isTypeV {
                ForEach(details.facts) { fact in
                    if fact.title == "Genuine NXP chip", details.hasValidSignature == false {
                        Caution("\(fact.title): \(fact.value)")
                    } else {
                        DashboardFact(title: fact.title, value: fact.value)
                    }
                }
            }
            if tag.isType2, session.tagDetails == nil, isIdle {
                Button("Read Model and Lock State") { session.readDetails() }
            }
            actions(tag)
        }
    }

    @ViewBuilder private func actions(_ tag: PM5USBSession.Tag) -> some View {
        if tag.classicSize != nil {
            HStack {
                Picker("Key type", selection: $keyType) {
                    Text("Key A").tag(PM5MifareClassic.KeyType.a)
                    Text("Key B").tag(PM5MifareClassic.KeyType.b)
                }
                .labelsHidden().fixedSize()
                SecureField("Key (12 hex digits)", text: $key).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
                Button("Read Card") {
                    if let bytes = try? PM5Hex.decode(key) { session.readClassic(key: bytes, keyType: keyType) }
                    key = ""
                }
                .disabled(!isIdle || key.count != 12 || !key.allSatisfy(\.isHexDigit))
            }
            Text("Reads the sectors this key opens. It doesn’t search for unknown keys, and the key isn’t saved.")
                .font(.caption).foregroundStyle(.secondary)
        } else if tag.isType2 {
            HStack {
                Button("Read Memory") { session.readMemory() }.buttonStyle(.borderedProminent)
                Button("Write to Tag…") { sheet = .write }
                Button("Lock for Good…") { sheet = .lock }
                    .disabled(session.tagDetails?.writing != .open && session.tagDetails?.writing != .partlyLocked)
                    .help(session.tagDetails?.writing == .partlyLocked
                          ? "This tag is only partly locked. Locking it again is safe and completes it."
                          : "Makes this tag read-only for good. Nobody can undo this.")
            }
            .disabled(!isIdle)
        } else if tag.isTypeV {
            Button("Read Memory") { session.readMemory() }.buttonStyle(.borderedProminent).disabled(!isIdle)
        } else if case .lf(let fob) = tag {
            if PM5LFCopy.supports(fob) {
                Button("Copy to a Blank…") { sheet = .copy }.disabled(!isIdle)
            } else {
                Text(fob.detail == "Holds more data than this ID"
                     ? "This fob holds more than its ID, so this app can’t copy it."
                     : "This app can copy only EM410x and HID Prox fobs.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } else if !tag.isOther {
            Text("This app can’t read this tag’s memory.").font(.callout).foregroundStyle(.secondary)
        }
    }

    // MARK: - Memory

    private func memory(_ capture: MemoryFile) -> some View {
        WorkbenchSection(title: "Last read") {
            DashboardFact(title: capture.family, value: "\(capture.uid) · \(capture.bytes.count.formatted()) bytes · \(capture.notes)")
            if let records = capture.records { RecordList(records: records) }
            DisclosureGroup("Memory bytes") { MemoryBytesView(bytes: capture.bytes).id(capture.id) }
            HStack {
                Menu("Compare") {
                    Button("Use as Reference") { compare(capture, as: .reference) }
                    Button("Use as Comparison") { compare(capture, as: .candidate) }
                }
                .fixedSize()
                Button("Save as JSON…") {
                    do {
                        export = TextReport(text: String(decoding: try capture.encoded(), as: UTF8.self))
                        isSaving = true
                    } catch { model.fail("Couldn’t save this read", error) }
                }
                .help("The iPhone app can import this file")
                if session.problem == nil, let backup = session.backup { BackupButton(url: backup) }
            }
        }
        .fileExporter(isPresented: $isSaving, document: export, contentType: .json, defaultFilename: capture.name) {
            if case .failure(let error) = $0 { model.fail("Couldn’t save this read", error) }
        }
    }

    private var librarySave: some View {
        let tag = session.state == .connected ? session.tag : nil
        return Group {
            if let capture = session.capture, let tag {
                Menu("Save to Library") {
                    Button("Save Last Read") { model.library.save(capture) }
                    Button("Save Found Tag ID") { model.saveTagToLibrary(tag) }
                }
                .fixedSize()
            } else if let capture = session.capture {
                Button("Save to Library") { model.library.save(capture) }
            } else if let tag {
                Button("Save to Library") { model.saveTagToLibrary(tag) }
            }
        }
        .disabled(model.library.isLoading)
    }

    private func compare(_ capture: MemoryFile, as slot: DesktopModel.MemorySlot) {
        model.setMemory(capture, slot: slot)
        model.page = .memory
    }
}

private extension PM5USBSession.Tag {
    var isLF: Bool { if case .lf = self { return true } else { return false } }
    var isOther: Bool { if case .other = self { return true } else { return false } }
}

/// The links and text on a tag, as a phone would see them.
struct RecordList: View {
    let records: [PM5NDEFRecord]

    var body: some View {
        if records.isEmpty {
            Text("No link or text on this tag").font(.callout).foregroundStyle(.secondary)
        } else {
            ForEach(records) { record in
                Label {
                    Text(record.value.displayText).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: record.type == "U" ? "link" : record.type == "T" ? "text.alignleft"
                        : record.type == PM5NDEF.wifiType ? "wifi" : "square.stack.3d.up")
                        .accessibilityLabel(record.type == "U" ? "Link" : record.type == "T" ? "Text"
                            : record.type == PM5NDEF.wifiType ? "Wi-Fi" : "Record \(record.type)")
                }
            }
        }
    }
}
