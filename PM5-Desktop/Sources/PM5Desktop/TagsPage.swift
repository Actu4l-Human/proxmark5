import AppKit
import PM5DesktopCore
import PM5Wire
import SwiftUI

@MainActor
struct TagsPage: View {
    @Bindable var model: DesktopModel
    @State private var format = PM5LFFormat.em410x
    @State private var key = ""
    @State private var keyType = PM5MifareClassic.KeyType.a
    @State private var isWriting = false
    @State private var export = TextReport(text: "")
    @State private var isSaving = false

    private var session: PM5USBSession { model.session }
    private var isIdle: Bool { session.state == .connected && session.operation == nil }

    var body: some View {
        WorkbenchSection {
            connection
            if let notice = session.notice {
                Label { Text(notice) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            if let problem = session.problem {
                Caution(problem)
                if let backup = session.backup { showBackup(backup) }
            }
        }
        if session.state == .connected {
            find
            if let tag = session.tag { details(tag) }
        }
        if let capture = session.capture { memory(capture) }
    }

    // MARK: - Connection

    @ViewBuilder private var connection: some View {
        switch session.state {
        case .connected:
            Headline(title: "PM5 connected", detail: connectedDetail) {
                Button("Disconnect") { model.disconnect() }.disabled(session.operation?.canStop == false)
            }
        case .connecting:
            HStack { ProgressView().controlSize(.small); Text("Connecting…").font(.headline) }
        case .disconnected:
            Headline(title: model.ports.isEmpty ? "No PM5 connected" : "Use your PM5 from this Mac",
                     detail: model.ports.isEmpty ? "Plug it into this Mac with the USB port next to its button."
                        : "Find, read and write tags over USB. Disconnect the iPhone app from this PM5 first.") {
                if model.ports.count > 1 {
                    Picker("PM5", selection: $model.port) {
                        Text("Choose a PM5").tag(nil as USBPort?)
                        ForEach(model.ports, id: \.self) { Text($0.rawValue.replacingOccurrences(of: "/dev/cu.", with: "")).tag(Optional($0)) }
                    }
                    .labelsHidden().frame(maxWidth: 200)
                }
                Button("Connect") { model.connect() }.buttonStyle(.borderedProminent).disabled(!model.canConnect)
            }
        }
    }

    private var connectedDetail: String {
        PM5Capabilities.line("OS", in: session.osVersion ?? "").map { "OS \($0.firmwareVersion)" } ?? "Ready to find tags"
    }

    // MARK: - Find

    private var find: some View {
        WorkbenchSection(title: "Find a tag") {
            if let operation = session.operation {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(operation.title + "…")
                        if !operation.progress.isEmpty { Text(operation.progress).font(.caption).foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if operation.canStop { Button("Stop") { session.stop() }.keyboardShortcut(.cancelAction) }
                }
            } else {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("NFC tags and cards")
                        Text("13.56 MHz: NTAG, Ultralight, MIFARE Classic, ISO 15693").font(.caption).foregroundStyle(.secondary)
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
            DashboardFact(title: tag.isLF ? "ID" : "UID", value: tag.uid, monospaced: true)
            if case .lf(let found) = tag, let detail = found.detail { DashboardFact(title: "Decoded", value: detail) }
            if case .typeA(let found) = tag { DashboardFact(title: "ATQA · SAK", value: "\(found.atqa) · \(found.sak)", monospaced: true) }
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
            } else if tag.isType2 || tag.isTypeV {
                HStack {
                    Button("Read Memory") { session.readMemory() }.buttonStyle(.borderedProminent)
                    if tag.isType2 { Button("Write Link or Text…") { isWriting = true } }
                }
                .disabled(!isIdle)
            } else if !tag.isLF {
                Text("This app can’t read this tag’s memory.").font(.callout).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $isWriting) { WriteSheet(uid: tag.uid) { session.write($0, toTag: tag.uid) } }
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
                if session.problem == nil, let backup = session.backup { showBackup(backup) }
            }
        }
        .fileExporter(isPresented: $isSaving, document: export, contentType: .json, defaultFilename: capture.name) {
            if case .failure(let error) = $0 { model.fail("Couldn’t save this read", error) }
        }
    }

    private func showBackup(_ backup: URL) -> some View {
        Button("Show Backup in Finder") { NSWorkspace.shared.activateFileViewerSelecting([backup]) }
            .help("The tag’s memory before the last write")
    }

    private func compare(_ capture: MemoryFile, as slot: DesktopModel.MemorySlot) {
        model.setMemory(capture, slot: slot)
        model.page = .memory
    }
}

private struct WriteSheet: View {
    let uid: String
    let write: (PM5NDEFContent) -> Void
    @State private var isLink = true
    @State private var value = ""
    @State private var authorized = false
    @Environment(\.dismiss) private var dismiss

    private var trimmed: String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var needsScheme: Bool { isLink && !trimmed.isEmpty && URL(string: trimmed)?.scheme == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Write to this tag").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
                Text("UID \(uid)").font(.callout.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
            }
            Picker("Content", selection: $isLink) {
                Text("Link").tag(true)
                Text("Text").tag(false)
            }
            .pickerStyle(.segmented).labelsHidden()
            TextField(isLink ? "https://example.com" : "Text", text: $value, axis: isLink ? .horizontal : .vertical)
                .textFieldStyle(.roundedBorder).lineLimit(isLink ? 1...1 : 3...6)
            if needsScheme { Caution("Start the link with https:// or another scheme so phones can open it.") }
            Text("This replaces the link or text on the tag. Its current memory is saved on this Mac first, and the result is read back. "
                 + "Works with NTAG213, 215 and 216.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Toggle("This is my tag, or I have permission to change it", isOn: $authorized)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Write Tag") {
                    write(isLink ? .uri(trimmed) : .text(value))
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(!authorized || trimmed.isEmpty || needsScheme || value.utf8.count > 2_048)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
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
                    Image(systemName: record.type == "U" ? "link" : record.type == "T" ? "text.alignleft" : "square.stack.3d.up")
                        .accessibilityLabel(record.type == "U" ? "Link" : record.type == "T" ? "Text" : "Record \(record.type)")
                }
            }
        }
    }
}

private extension PM5USBSession.Tag {
    var isLF: Bool { if case .lf = self { return true } else { return false } }
}
