import Foundation
import Observation

struct PM5IncomingFile: Identifiable, Sendable {
    enum Kind: Hashable, Sendable {
        case operatingSystem, module, binary, json

        var title: String {
            switch self {
            case .operatingSystem: "PM5 operating system image"
            case .module: "Bluetooth and Wi-Fi module image"
            case .binary: "Raw memory dump"
            case .json: "Tag export"
            }
        }

        var explanation: String {
            switch self {
            case .operatingSystem: "Choose this image for a PM5 OS update. Nothing is installed yet."
            case .module: "Choose this image for a Bluetooth and Wi-Fi module update. Nothing is installed yet."
            case .binary: "Add this memory dump to your vault."
            case .json: "Add this tag to your vault."
            }
        }

        var action: String {
            switch self {
            case .operatingSystem, .module: "Choose Image"
            case .binary, .json: "Add to Vault"
            }
        }
    }

    enum Failure: Error, Equatable {
        case unsupported, unreadable, tooLarge, invalidOS, updating

        var message: String {
            switch self {
            case .unsupported: "Open a PM5 firmware image, a .bin memory dump, or a .json tag export."
            case .unreadable: "PM5 Companion couldn’t read this file. Try opening it again from Files."
            case .tooLarge: "This file is too large to import."
            case .invalidOS: "Open the wireless PM5 OS file exported by PM5 Desktop or PM5-Updates."
            case .updating: "Wait for the firmware update to finish, then open the file again."
            }
        }
    }

    let id: UUID
    let name: String
    let size: Int
    let kind: Kind
    let url: URL
    fileprivate let inboxCopy: InboxCopy?

    fileprivate static func stage(_ source: URL, id: UUID, inboxCopy: InboxCopy?) throws -> Self {
        let name = source.lastPathComponent
        guard source.isFileURL, !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw Failure.unsupported
        }
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        try Task.checkCancellation()
        let ext = source.pathExtension.lowercased()
        let firmwareLimit = max(PM5VaultStorage.maximumOSImageBytes, PM5BWMFirmware.maximumImageBytes)
        let limit = ext == "json" ? PM5ArchiveStore.maximumImportBytes : firmwareLimit
        let bytes = try PM5BoundedFile.read(from: source, maximumBytes: limit)
        try Task.checkCancellation()
        let kind = try classify(bytes, extension: ext)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PM5-Incoming-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let copy = directory.appendingPathComponent(name, isDirectory: false)
        do {
            #if os(iOS)
            try bytes.write(to: copy, options: [.withoutOverwriting, .completeFileProtection])
            #else
            try bytes.write(to: copy, options: .withoutOverwriting)
            #endif
            try PM5SecureStorage.protect(copy)
            return Self(id: id, name: name, size: bytes.count, kind: kind, url: copy, inboxCopy: inboxCopy)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    private static func classify(_ bytes: Data, extension ext: String) throws -> Kind {
        if bytes.starts(with: [0x7F, 0x45, 0x4C, 0x46]) {
            guard bytes.count <= PM5VaultStorage.maximumOSImageBytes else { throw Failure.tooLarge }
            do { _ = try PM5VaultStorage.validateOSImage(bytes) } catch { throw Failure.invalidOS }
            return .operatingSystem
        }
        // The existing parser only reads the header and application descriptor.
        if bytes.first == 0xE9, (try? PM5BWMFirmware.Image(bytes: bytes.prefix(288))) != nil {
            guard bytes.count <= PM5BWMFirmware.maximumImageBytes else { throw Failure.tooLarge }
            return .module
        }
        guard !bytes.isEmpty else { throw Failure.unreadable }
        switch ext {
        case "elf": throw Failure.invalidOS
        case "bin":
            guard bytes.count <= PM5ArchiveStore.maximumDumpBytes else { throw Failure.tooLarge }
            return .binary
        case "json": return .json
        default: throw Failure.unsupported
        }
    }

    fileprivate func removeCopy() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    fileprivate struct InboxCopy: Sendable {
        private let url: URL
        private let directory: URL
        private let identity: Identity

        private struct Identity: Equatable, Sendable {
            let volume: UInt64
            let file: UInt64

            init?(_ url: URL) {
                guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                      attributes[.type] as? FileAttributeType == .typeRegular,
                      let volume = attributes[.systemNumber] as? NSNumber,
                      let file = attributes[.systemFileNumber] as? NSNumber else { return nil }
                self.volume = volume.uint64Value
                self.file = file.uint64Value
            }
        }

        init?(_ source: URL, inbox: URL?) {
            guard source.isFileURL, let inbox, let identity = Identity(source) else { return nil }
            let directory = inbox.standardizedFileURL.resolvingSymlinksInPath()
            guard source.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath() == directory else { return nil }
            url = directory.appendingPathComponent(source.lastPathComponent, isDirectory: false)
            self.directory = directory
            self.identity = identity
        }

        func remove() {
            // The path alone does not authorize deleting a replacement document.
            guard directory.resolvingSymlinksInPath() == directory, Identity(url) == identity else { return }
            try? FileManager.default.removeItem(at: url)
        }

    }

    /// iOS copies every file the app opens into `Documents/Inbox`. A copy the app never finished handling, because
    /// it was killed or stayed locked, would otherwise stay for good with default file protection and in backups.
    /// At launch nothing is in flight, so every regular file there is such a leftover.
    static func sweepInbox(in documents: URL) {
        let inbox = documents.appendingPathComponent("Inbox", isDirectory: true)
        guard inbox.resolvingSymlinksInPath() == inbox.standardizedFileURL,
              let items = try? FileManager.default.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for item in items where (try? item.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true {
            try? FileManager.default.removeItem(at: item)
        }
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var folder = inbox
        try? folder.setResourceValues(values)
    }
}

@MainActor
@Observable
final class PM5IncomingFiles {
    private(set) var pending: PM5IncomingFile?
    private(set) var failure: PM5IncomingFile.Failure?
    @ObservationIgnored private var staging: Task<Void, Never>?
    @ObservationIgnored private var stagingID: UUID?
    @ObservationIgnored private var sourceURL: URL?

    func receive(_ source: URL, inbox: URL?, updating: Bool) {
        // iOS can deliver the same Inbox URL before the first delivery has been handled.
        guard source != sourceURL else { return }
        let inboxCopy = PM5IncomingFile.InboxCopy(source, inbox: inbox)
        if updating {
            inboxCopy?.remove()
            failure = .updating
            return
        }
        if let pending { finish(pending) }
        pending = nil
        failure = nil
        sourceURL = source
        let id = UUID()
        stagingID = id
        let previous = staging
        previous?.cancel()
        staging = Task { [weak self] in
            await previous?.value
            guard !Task.isCancelled else {
                if self?.sourceURL != source { inboxCopy?.remove() }
                return
            }
            let worker = Task.detached(priority: .userInitiated) { () throws -> PM5IncomingFile in
                try PM5IncomingFile.stage(source, id: id, inboxCopy: inboxCopy)
            }
            let result = await withTaskCancellationHandler {
                await worker.result
            } onCancel: { worker.cancel() }
            guard let self, self.stagingID == id else {
                if case .success(let file) = result { file.removeCopy() }
                if self?.sourceURL != source { inboxCopy?.remove() }
                return
            }
            self.staging = nil
            self.stagingID = nil
            switch result {
            case .success(let file): self.pending = file
            case .failure(let error):
                inboxCopy?.remove()
                self.sourceURL = nil
                if case PM5StorageError.fileTooLarge = error {
                    self.failure = .tooLarge
                } else {
                    self.failure = (error as? PM5IncomingFile.Failure) ?? .unreadable
                }
            }
        }
    }

    func waitForStaging() async { await staging?.value }

    func take(_ file: PM5IncomingFile) -> Bool {
        guard pending?.id == file.id else { return false }
        pending = nil
        sourceURL = nil
        return true
    }

    func cancel(_ file: PM5IncomingFile) {
        if take(file) { finish(file) }
    }

    func finish(_ file: PM5IncomingFile) {
        file.removeCopy()
        file.inboxCopy?.remove()
    }

    func refuse(_ file: PM5IncomingFile) {
        guard take(file) else { return }
        finish(file)
        failure = .updating
    }

    func takeFailure() -> PM5IncomingFile.Failure? {
        defer { failure = nil }
        return failure
    }
}
