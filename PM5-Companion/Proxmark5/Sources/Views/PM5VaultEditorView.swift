import CoreTransferable
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

@MainActor
struct PM5VaultEditorView: View {
    enum Record {
        case tag(SavedTag)
        case dump(SavedDump)

        var name: String {
            switch self {
            case .tag(let tag): return tag.label
            case .dump(let dump): return dump.name
            }
        }

        var collection: String? {
            switch self {
            case .tag(let tag): return tag.collection
            case .dump(let dump): return dump.collection
            }
        }

        var notes: String {
            switch self {
            case .tag(let tag): return tag.notes ?? ""
            case .dump(let dump): return dump.notes
            }
        }

        var photoJPEG: Data? {
            switch self {
            case .tag(let tag): return tag.photoJPEG
            case .dump(let dump): return dump.photoJPEG
            }
        }

        var isTag: Bool {
            if case .tag = self { return true }
            return false
        }
    }

    @ObservedObject var model: PM5ViewModel
    let record: Record
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var collection: String
    @State private var notes: String
    @State private var photoJPEG: Data?
    @State private var photoSelection: PhotosPickerItem?
    @State private var photoError: String?
    @State private var saveFailed = false
    @State private var saving = false

    init(model: PM5ViewModel, record: Record) {
        self.model = model
        self.record = record
        _name = State(initialValue: record.name)
        _collection = State(initialValue: record.collection ?? "")
        _notes = State(initialValue: record.notes)
        _photoJPEG = State(initialValue: record.photoJPEG)
    }

    private var collectionName: String { collection.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanedNotes: String { notes.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var cleanedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var notesLength: Int { record.isTag ? cleanedNotes.utf8.count : cleanedNotes.count }
    private var canSave: Bool {
        valid && hasChanges && !saving && photoSelection == nil
            && !model.isBusy && model.radioMode == .none && !model.isVaultBusy
    }
    private var valid: Bool {
        !cleanedName.isEmpty && cleanedName.count <= 120 && collectionName.utf8.count <= 80 && notesLength <= 2048
    }
    private var hasChanges: Bool {
        name != record.name || notes != record.notes || collection != (record.collection ?? "")
            || photoJPEG != record.photoJPEG
    }

    var body: some View {
        Form {
            Section {
                TextField(record.isTag ? "Tag label" : "Snapshot name", text: $name)
                TextField("Collection name", text: $collection)
                    .textInputAutocapitalization(.words)
                    .accessibilityIdentifier("vault.editor.collection")
                collectionMenu
            } header: {
                Text("Details")
            } footer: {
                Text("Type a new collection or choose an existing one. A blank collection leaves the record unfiled.")
                if collectionName.utf8.count > 80 { Text("Collection names are limited to 80 UTF-8 bytes.") }
                if cleanedName.isEmpty || cleanedName.count > 120 { Text("Enter a name of up to 120 characters.") }
            }
            Section {
                TextField("Notes", text: $notes, axis: .vertical)
                    .lineLimit(4...10)
                    .accessibilityIdentifier("vault.editor.notes")
            } header: {
                Text("Notes")
            } footer: {
                Text(record.isTag ? "\(notesLength) / 2048 UTF-8 bytes" : "\(notesLength) / 2048 characters")
            }
            photoSection
            if saveFailed {
                Section { Text("Changes were not saved. Your edits are still here; try again.") }
            }
        }
        .navigationTitle(record.isTag ? "Edit tag" : "Edit snapshot")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button(saving ? "Saving…" : "Save", action: save)
                    .disabled(!canSave)
                    .accessibilityIdentifier("vault.editor.save")
            }
        }
        .disabled(saving)
        .task(id: photoSelection) { await importSelectedPhoto() }
    }

    @ViewBuilder
    private var collectionMenu: some View {
        let names = PM5VaultCollection.names(tags: model.savedTags, dumps: model.savedDumps)
        if !names.isEmpty || !collection.isEmpty {
            Menu("Choose collection", systemImage: "folder") {
                Button("Leave unfiled") { collection = "" }
                ForEach(names, id: \.self) { name in
                    Button(name) { collection = name }
                }
            }
        }
    }

    private var photoSection: some View {
        Section {
            if let photoJPEG, let photo = UIImage(data: photoJPEG) {
                Image(uiImage: photo)
                    .resizable().scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: 260)
                    .accessibilityLabel("Attached photo")
            }
            let hasPhoto = photoJPEG != nil
            PhotosPicker(selection: $photoSelection, matching: .images, preferredItemEncoding: .current) {
                let photoLabel: LocalizedStringKey = hasPhoto ? "Replace photo" : "Attach photo"
                Label(photoLabel, systemImage: "photo")
            }
            .disabled(photoSelection != nil || model.isBusy || model.radioMode != .none)
            .accessibilityIdentifier("vault.editor.photo")
            if photoSelection != nil { ProgressView("Preparing photo…") }
            if hasPhoto {
                Button("Remove photo", role: .destructive) {
                    photoJPEG = nil
                    photoError = nil
                }
                .disabled(photoSelection != nil)
            }
            if let photoError { Text(photoError).font(.caption).foregroundStyle(.secondary) }
        } header: {
            Text("Photo")
        } footer: {
            Text("The vault keeps a resized JPEG without the original photo metadata. Changes apply when you tap Save.")
        }
    }

    private func importSelectedPhoto() async {
        guard let selection = photoSelection else { return }
        photoError = nil
        do {
            guard let photo = try await selection.loadTransferable(type: PM5VaultPhotoTransfer.self) else {
                throw PM5VaultPhoto.ImportError.unreadableImage
            }
            try Task.checkCancellation()
            photoJPEG = photo.jpeg
        } catch {
            guard !Task.isCancelled else { return }
            photoError = (error as? PM5VaultPhoto.ImportError)?.localizedDescription
                ?? "The selected photo could not be loaded. Choose another photo or try again."
        }
        photoSelection = nil
    }

    private func save() {
        guard canSave else { return }
        saving = true
        saveFailed = false
        let collection = collectionName.isEmpty ? nil : collectionName
        Task {
            let success: Bool
            switch record {
            case .tag(var tag):
                tag.label = cleanedName
                tag.collection = collection
                tag.notes = cleanedNotes.isEmpty ? nil : cleanedNotes
                tag.photoJPEG = photoJPEG
                success = await model.updateVaultTag(tag)
            case .dump(var dump):
                dump.name = cleanedName
                dump.collection = collection
                dump.notes = cleanedNotes
                dump.photoJPEG = photoJPEG
                success = await model.updateVaultDump(dump)
            }
            saving = false
            if success { dismiss() } else { saveFailed = true }
        }
    }
}

private struct PM5VaultPhotoTransfer: Transferable {
    let jpeg: Data

    static var transferRepresentation: some TransferRepresentation {
        // Import from the provider's temporary file; never load an unbounded Data representation.
        FileRepresentation<Self>(importedContentType: .image, shouldAttemptToOpenInPlace: true) { received in
            let accessed = received.file.startAccessingSecurityScopedResource()
            defer { if accessed { received.file.stopAccessingSecurityScopedResource() } }
            return Self(jpeg: try PM5VaultPhoto.makeJPEG(from: received.file))
        }
    }
}
