import AppKit
import PM5DesktopCore
import PM5Wire
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct LibraryPage: View {
    @Bindable var model: DesktopModel
    @State private var query = ""
    @State private var sort = Sort.date
    @State private var collection = CollectionFilter.all
    @State private var selection: URL?
    @State private var isImporting = false
    @State private var pendingDelete: TagLibrary.Record?

    private enum Sort: String, CaseIterable { case date = "Newest first", name = "Name" }
    private enum CollectionFilter: Hashable { case all, unfiled, named(String) }
    private var library: LibraryWorkbench { model.library }

    private var collections: [String] {
        Set(library.records.compactMap { $0.entry?.collection }).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    private var matchingRecords: [TagLibrary.Record] {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return library.records.filter { record in
            guard let entry = record.entry else { return false }
            switch collection {
            case .all: break
            case .unfiled: if entry.collection != nil { return false }
            case .named(let name): if entry.collection != name { return false }
            }
            return term.isEmpty || [entry.name, entry.notes, entry.collection ?? "", entry.family, entry.uid, entry.identity?.detail ?? ""]
                .contains { $0.localizedStandardContains(term) }
        }.sorted { first, second in
            guard let lhs = first.entry, let rhs = second.entry else { return false }
            if sort == .name {
                let order = lhs.name.localizedStandardCompare(rhs.name)
                if order != .orderedSame { return order == .orderedAscending }
            }
            if lhs.createdAt != rhs.createdAt { return lhs.createdAt > rhs.createdAt }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Headline(title: "Your tag library", detail: "Keep tag memory and IDs on this Mac. Drop JSON or BIN files here to import them.") {
                Button("Import Files…") { isImporting = true }.buttonStyle(.borderedProminent).disabled(library.isLoading)
            }
            LibraryFeedback(library: library)
            savedTags
            backups
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.json, UTType(filenameExtension: "bin") ?? .data],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): library.importFiles(urls)
            case .failure: model.fail("Couldn’t open the selected files", TagLibrary.Failure.unsupportedFile)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            guard !library.isLoading else { return false }
            let files = urls.filter(\.isFileURL)
            guard files.contains(where: { ["json", "bin"].contains($0.pathExtension.lowercased()) }) else { return false }
            library.importFiles(files)
            return true
        }
        .alert("Move this item to the Trash?", isPresented: Binding(get: { pendingDelete != nil }, set: {
            if !$0 { pendingDelete = nil }
        }), presenting: pendingDelete) { record in
            Button("Move to Trash", role: .destructive) { library.trash(record) }
            Button("Cancel", role: .cancel) { }
        } message: { record in
            Text((record.entry?.name ?? record.url.lastPathComponent).displayText)
        }
        .task { library.refresh() }
        .onChange(of: model.session.backup) { _, _ in library.refresh() }
    }

    private var savedTags: some View {
        let matching = matchingRecords
        let collections = collections
        let unreadable = library.records.filter { $0.entry == nil }
        return WorkbenchSection(title: "Saved tags") {
            HStack {
                TextField("Search library", text: $query).textFieldStyle(.roundedBorder)
                Picker("Collection", selection: $collection) {
                    Text("All collections").tag(CollectionFilter.all)
                    Text("Unfiled").tag(CollectionFilter.unfiled)
                    if case .named(let name) = collection, !collections.contains(name) {
                        Text(name.displayText).tag(collection)
                    }
                    ForEach(collections, id: \.self) { name in Text(name.displayText).tag(CollectionFilter.named(name)) }
                }
                .fixedSize()
                Picker("Sort", selection: $sort) {
                    ForEach(Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .fixedSize()
            }
            if let error = library.libraryError { Caution(error) }
            if matching.isEmpty, library.libraryError == nil, !library.isLoading {
                Text(library.records.isEmpty ? "No saved tags yet. Import a memory file or save a tag from Tags."
                     : query.isEmpty && collection == .all ? "No readable saved tags." : "No saved tags match your search or collection.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if !matching.isEmpty {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(matching) { record in
                        if let entry = record.entry {
                            Button { selection = selection == record.url ? nil : record.url } label: {
                                LibraryEntryLabel(entry: entry, date: entry.createdAt, selected: selection == record.url)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selection == record.url ? .isSelected : [])
                        }
                        Divider()
                    }
                }
            }
            ForEach(unreadable) { record in
                HStack {
                    Caution("Unreadable file: \(record.url.lastPathComponent.displayText)")
                    Spacer()
                    Button("Show in Finder") { show(record) }
                }
            }
            if let record = matching.first(where: { $0.url == selection }), let entry = record.entry {
                LibraryEntryDetail(model: model, entry: entry) { pendingDelete = record }.id(entry.id)
            }
        }
    }

    private var backups: some View {
        WorkbenchSection(title: "Backups") {
            Text("Copies made automatically before writing to a tag.").font(.callout).foregroundStyle(.secondary)
            if let error = library.backupError { Caution(error) }
            if library.backups.isEmpty, library.backupError == nil, !library.isLoading {
                Text("No backups yet.").font(.callout).foregroundStyle(.secondary)
            }
            LazyVStack(alignment: .leading, spacing: 12) {
                ForEach(library.backups) { record in
                    HStack {
                        if let entry = record.entry {
                            LibraryEntryLabel(entry: entry, date: record.modifiedAt)
                        } else {
                            Caution("Unreadable backup: \(record.url.lastPathComponent.displayText)")
                            Spacer()
                        }
                        if record.entry != nil {
                            Button("Keep in Library") { library.keep(record) }.disabled(library.isLoading)
                        }
                        Button("Show in Finder") { show(record) }
                        Button("Delete…", role: .destructive) { pendingDelete = record }.disabled(library.isLoading)
                    }
                    Divider()
                }
            }
        }
    }

    private func show(_ record: TagLibrary.Record) { NSWorkspace.shared.activateFileViewerSelecting([record.url]) }
}

private struct LibraryEntryLabel: View {
    let entry: TagLibrary.Entry
    let date: Date
    var selected = false

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: selected ? "checkmark.circle.fill" : entry.memory == nil ? "tag" : "doc.text").accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name.displayText).fontWeight(.medium)
                Text("\(entry.family.displayText) · \(entry.uid.displayText)").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(date.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

@MainActor
struct LibraryEntryDetail: View {
    let model: DesktopModel
    let entry: TagLibrary.Entry
    let delete: () -> Void
    @State private var isEditing = false
    @State private var isExporting = false
    @State private var export = LibraryExport(data: Data())
    @State private var exportType = UTType.json

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            Text(entry.name.displayText).font(.headline).accessibilityAddTraits(.isHeader)
            DashboardFact(title: entry.identity?.lfFormat == nil ? "UID" : "ID", value: entry.uid.displayText, monospaced: true)
            if let collection = entry.collection { DashboardFact(title: "Collection", value: collection.displayText) }
            if !entry.notes.isEmpty { DashboardFact(title: "Notes", value: entry.notes.displayText) }
            if let decoded = entry.identity?.detail { DashboardFact(title: "Decoded", value: decoded.displayText) }
            if let memory = entry.memory {
                DashboardFact(title: "Memory", value: "\(memory.bytes.count.formatted()) bytes")
                if let photo = memory.photoJPEG, let image = NSImage(data: photo) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: 180, maxHeight: 120)
                        .accessibilityLabel("Saved tag photo")
                }
                if let records = memory.records { RecordList(records: records) }
                DisclosureGroup("Memory bytes") { MemoryBytesView(bytes: memory.bytes) }
            } else {
                Text("This entry has an ID only. Its JSON is for PM5 Desktop; the iPhone app imports memory files.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            actions
        }
        .sheet(isPresented: $isEditing) { LibraryEditor(entry: entry, library: model.library) }
        .fileExporter(isPresented: $isExporting, document: export, contentType: exportType, defaultFilename: filename) {
            if case .failure = $0 { model.fail("Couldn’t export this item", CocoaError(.fileWriteUnknown)) }
        }
    }

    private var actions: some View {
        HStack {
            Button("Rename and Edit…") { isEditing = true }
            if let memory = entry.memory {
                Menu("Compare") {
                    Button("Use as Reference") { model.compareLibraryMemory(memory, in: .reference) }
                    Button("Use as Comparison") { model.compareLibraryMemory(memory, in: .candidate) }
                }
                .fixedSize()
                if PM5Type2Saved(family: memory.family, bytes: memory.bytes, notes: memory.notes) != nil {
                    Button("Write to Tag…") { model.restoreFromLibrary(memory) }
                }
                Button("Export as BIN…") { beginExport(memory.bytes, as: LibraryExport.binary) }
            }
            Button("Export as JSON…") {
                do { beginExport(try entry.json(), as: .json) }
                catch { model.fail("Couldn’t export this item", error) }
            }
            Spacer()
            Button("Delete…", role: .destructive, action: delete)
        }
        .disabled(model.library.isLoading)
    }

    private var filename: String {
        var name = ""
        var length = 0
        for character in entry.name.displayText {
            let safe: Character = character.isLetter || character.isNumber || " -_".contains(character) ? character : "-"
            length += safe.utf8.count
            guard length <= 180 else { break }
            name.append(safe)
        }
        if name.isEmpty { name = "PM5 entry" }
        return name + (exportType == .json ? ".json" : ".bin")
    }

    private func beginExport(_ data: Data, as type: UTType) {
        export = LibraryExport(data: data)
        exportType = type
        isExporting = true
    }
}

@MainActor
private struct LibraryEditor: View {
    let entry: TagLibrary.Entry
    let library: LibraryWorkbench
    @State private var name: String
    @State private var collection: String
    @State private var notes: String
    @Environment(\.dismiss) private var dismiss

    init(entry: TagLibrary.Entry, library: LibraryWorkbench) {
        self.entry = entry
        self.library = library
        _name = State(initialValue: entry.name)
        _collection = State(initialValue: entry.collection ?? "")
        _notes = State(initialValue: entry.notes)
    }

    private var isValid: Bool {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...120).contains(title.count) && notes.trimmingCharacters(in: .whitespacesAndNewlines).count <= 2_048
            && collection.trimmingCharacters(in: .whitespacesAndNewlines).utf8.count <= 80
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit library item").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            TextField("Name", text: $name)
            TextField("Collection (optional)", text: $collection)
            TextField("Notes (optional)", text: $notes, axis: .vertical).lineLimit(3...6)
            if !isValid { Caution("Enter a name of up to 120 characters, a short collection name and notes of up to 2,048 characters.") }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save Changes") {
                    library.edit(entry, name: name, notes: notes, collection: collection)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!isValid || library.isLoading)
            }
        }
        .textFieldStyle(.roundedBorder)
        .padding(22)
        .frame(width: 440)
    }
}

@MainActor
struct LibraryFeedback: View {
    let library: LibraryWorkbench

    var body: some View {
        if library.isLoading { ProgressView("Working with the library…").controlSize(.small) }
        if let problem = library.problem { Caution(problem) }
        if let message = library.message {
            Label(message, systemImage: "checkmark.circle").font(.callout).foregroundStyle(.secondary)
        }
    }
}

private struct LibraryExport: FileDocument {
    static let binary = UTType(filenameExtension: "bin") ?? .data
    static let readableContentTypes: [UTType] = []
    static let writableContentTypes: [UTType] = [.json, binary]
    let data: Data

    init(data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper { FileWrapper(regularFileWithContents: data) }
}
