import Foundation
import CryptoKit

/// Owns all vault state and performs bounded file IO, JSON work and durable
/// commits away from MainActor. No operation suspends between reading the
/// current collection and committing its replacement.
actor PM5VaultStorage {
    enum VaultKind: String, CaseIterable, Identifiable, Sendable {
        case tags, dumps
        var id: String { rawValue }
    }

    struct RecoveryInspection: Sendable, Identifiable {
        let id: UUID
        let kind: VaultKind
        let byteCount: UInt64
    }

    private struct InspectedSource {
        let inspection: RecoveryInspection
        let url: URL
        let digest: Data
    }
    private enum RecoveryError: String, LocalizedError {
        case notDamaged = "Only an existing, readable vault with invalid contents can be recovered."
        case confirmationRequired = "Confirm replacement of the damaged vault before continuing."
        case inspectionRequired = "Inspect the damaged vault again before recovery."
        case archiveFull = "The recovery archive is full. Export and manage preserved files before retrying."
        case invalidEvidence = "The preserved evidence reference is invalid."
        var errorDescription: String? { rawValue }
    }
    private static let maximumEvidenceBytes = 16 * 1024 * 1024
    private let tagLocation: @Sendable () throws -> URL
    private let dumpLocation: @Sendable () throws -> URL
    private let recoveryWriter: @Sendable (Data, URL) throws -> Void
    private var inspections: [VaultKind: InspectedSource] = [:]

    struct Snapshot: Sendable {
        let version: UInt64
        let tags: [SavedTag]
        let dumps: [SavedDump]
        let tagError: String?
        let dumpError: String?
    }

    struct ImportedDump: Sendable {
        let dump: SavedDump
        let snapshot: Snapshot
    }

    struct Failure: LocalizedError, Sendable {
        let message: String
        let snapshot: Snapshot
        var errorDescription: String? { message }
    }

    nonisolated let recoveryJournal: PM5RecoveryJournal
    nonisolated let inventoryLocation: @Sendable () throws -> URL
    nonisolated let tuningLocation: @Sendable () throws -> URL
    private let tagStore: SavedTagStore
    private let dumpStore: PM5ArchiveStore
    private var tags: [SavedTag] = []
    private var dumps: [SavedDump] = []
    private var tagsLoaded = false
    private var dumpsLoaded = false
    private var tagError: String?
    private var dumpError: String?
    private var version: UInt64 = 0

    init(tagLocation: @escaping @Sendable () throws -> URL = { try PM5SecureStorage.fileURL(named: "saved-tags.json") },
         dumpLocation: @escaping @Sendable () throws -> URL = { try PM5SecureStorage.fileURL(named: "pm5-dumps.json") },
         writer: @escaping @Sendable (Data, URL) throws -> Void = { data, url in
             try PM5SecureStorage.save(data, to: url)
         }) {
        self.tagLocation = tagLocation
        self.dumpLocation = dumpLocation
        self.recoveryWriter = writer
        inventoryLocation = {
            try dumpLocation().deletingLastPathComponent().appendingPathComponent("pm5-inventory.json")
        }
        tuningLocation = {
            try dumpLocation().deletingLastPathComponent().appendingPathComponent("pm5-tuning-baselines.json")
        }
        recoveryJournal = PM5RecoveryJournal(location: {
            try dumpLocation().deletingLastPathComponent().appendingPathComponent("pm5-recovery.json")
        })
        tagStore = SavedTagStore(location: tagLocation, writer: writer)
        dumpStore = PM5ArchiveStore(location: dumpLocation, writer: writer)
    }

    func load(onlyFailed: Bool = false) -> Snapshot {
        if !onlyFailed || !tagsLoaded || tagError != nil {
            do {
                tags = try tagStore.load()
                tagsLoaded = true
                tagError = nil
            } catch { tagError = "Tag vault could not be loaded: \(error.localizedDescription)" }
        }
        if !onlyFailed || !dumpsLoaded || dumpError != nil {
            do {
                dumps = try dumpStore.load()
                dumpsLoaded = true
                dumpError = nil
            } catch { dumpError = "Memory vault could not be loaded: \(error.localizedDescription)" }
        }
        return snapshot()
    }

    private func location(_ kind: VaultKind) throws -> URL {
        try kind == .tags ? tagLocation() : dumpLocation()
    }

    // Read first: missing, locked and non-regular files are never classified
    // as corruption, and can never be replaced by this workflow. Oversized
    // vaults are unreadable by definition but can still be quarantined whole.
    private func requireDamaged(_ kind: VaultKind, at url: URL) throws {
        do {
            switch kind {
            case .tags: _ = try tagStore.load()
            case .dumps: _ = try dumpStore.load()
            }
            throw RecoveryError.notDamaged
        } catch is DecodingError { }
        catch PM5StorageError.invalidRecords { }
        catch PM5StorageError.fileTooLarge { }
    }

    func inspectDamagedVault(_ kind: VaultKind) throws -> RecoveryInspection {
        do {
            try Task.checkCancellation()
            let url = try location(kind)
            let fingerprint = try PM5BoundedFile.digestAndSize(of: url)
            if fingerprint.size <= UInt64(Self.maximumEvidenceBytes) {
                try requireDamaged(kind, at: url)
            }
            let inspection = RecoveryInspection(id: UUID(), kind: kind, byteCount: fingerprint.size)
            inspections[kind] = InspectedSource(inspection: inspection, url: url, digest: fingerprint.digest)
            return inspection
        } catch { throw failure(error) }
    }

    private func evidenceReference(for url: URL) -> URL {
        url.appendingPathExtension("recovery-evidence.json")
    }

    func exportVaultEvidence(_ kind: VaultKind) throws -> Data {
        do {
            try Task.checkCancellation()
            let url = try location(kind)
            if let source = inspections[kind] {
                guard url == source.url else { throw PM5StorageError.changedOnDisk }
                guard try PM5BoundedFile.digestAndSize(of: url).digest == source.digest else { throw PM5StorageError.changedOnDisk }
                return try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumEvidenceBytes)
            }
            let reference = evidenceReference(for: url)
            // A durable pointer is published before replacement. Even if the
            // replacement succeeds then reports an error, export selects the
            // original, including after process termination and relaunch.
            if let bytes = try PM5BoundedFile.readIfPresent(from: reference, maximumBytes: 1024) {
                let name = try JSONDecoder().decode(String.self, from: bytes)
                guard name.hasPrefix(url.lastPathComponent + ".damaged-"),
                      !name.contains("/"), !name.contains("\\"), name.hasSuffix(".json") else {
                    throw RecoveryError.invalidEvidence
                }
                return try PM5BoundedFile.read(from: url.deletingLastPathComponent().appendingPathComponent(name), maximumBytes: Self.maximumEvidenceBytes)
            }
            return try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumEvidenceBytes)
        } catch { throw failure(error) }
    }

    func recoverDamagedVault(_ kind: VaultKind, inspectionID: UUID, acknowledgeLoss: Bool) throws -> Snapshot {
        do {
            try Task.checkCancellation()
            guard acknowledgeLoss else { throw RecoveryError.confirmationRequired }
            guard let source = inspections[kind], source.inspection.id == inspectionID else { throw RecoveryError.inspectionRequired }
            let url = try location(kind)
            guard url == source.url else { throw PM5StorageError.changedOnDisk }
            // Re-verify the exact inspected bytes before any change.
            let fingerprint = try PM5BoundedFile.digestAndSize(of: url)
            guard fingerprint.digest == source.digest else { throw PM5StorageError.changedOnDisk }
            let prefix = url.lastPathComponent + ".damaged-"
            let directory = url.deletingLastPathComponent()
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            let archives = files.filter { $0.lastPathComponent.hasPrefix(prefix) }
            guard archives.count < 8 else { throw RecoveryError.archiveFull }
            // Reuse an identical archive instead of duplicating evidence per retry.
            var archive = try archives.sorted { $0.lastPathComponent < $1.lastPathComponent }
                .first { try PM5BoundedFile.digestAndSize(of: $0).digest == source.digest }
            if archive == nil {
                // Move the original into quarantine whole; no bounded read is
                // required, so any size can be preserved.
                let target = directory.appendingPathComponent(prefix + UUID().uuidString + ".json")
                try FileManager.default.moveItem(at: url, to: target)
                try PM5SecureStorage.protect(target)
                archive = target
            }
            // The archive and pointer use the protected writer independently of
            // the injected replacement writer. Never remove preserved originals.
            try PM5SecureStorage.save(JSONEncoder().encode(archive!.lastPathComponent), to: evidenceReference(for: url))
            // Once evidence is durable, export must use it even if replacement
            // changes the active file and subsequently reports failure.
            inspections[kind] = nil
            try recoveryWriter(Data("[]".utf8), url)
            switch kind {
            case .tags: tags = try tagStore.load(); tagsLoaded = true; tagError = nil
            case .dumps: dumps = try dumpStore.load(); dumpsLoaded = true; dumpError = nil
            }
            return snapshot()
        } catch { throw failure(error) }
    }

    func addTag(_ tag: SavedTag) throws -> Snapshot {
        try requireTagsLoaded()
        var tag = tag
        trimAnnotations(of: &tag)
        let sameLabel = tags.firstIndex { $0.uid == tag.uid && $0.label == tag.label && $0.scanFamily == tag.scanFamily }
        if let index = sameLabel ?? originalScanIndex(for: tag) {
            // The original identity and annotations are user data. The scan
            // does not supply edits to them, even after the label has changed.
            var reordered = tags
            let original = reordered.remove(at: index)
            reordered.insert(original, at: 0)
            return try commitTags(reordered)
        }
        return try commitTags([tag] + tags)
    }

    private func originalScanIndex(for tag: SavedTag) -> Int? {
        guard let family = tag.scanFamily, tag.label == family.rawValue else { return nil }
        var match: Int?
        for index in tags.indices where tags[index].uid == tag.uid && tags[index].scanFamily == family {
            if match != nil { return nil }
            match = index
        }
        return match
    }

    func updateTag(_ item: SavedTag) throws -> Snapshot {
        try requireTagsLoaded()
        guard let index = tags.firstIndex(where: { $0.id == item.id }) else { throw failure(EditError.recordMissing) }
        var updated = tags
        updated[index].replaceLabel(item.label)
        updated[index].collection = item.collection
        updated[index].notes = item.notes
        updated[index].photoJPEG = item.photoJPEG
        trimAnnotations(of: &updated[index])
        return try commitTags(updated)
    }

    func addInventoryTags(_ items: [SavedTag]) throws -> Snapshot {
        try requireTagsLoaded()
        func uidKey(_ uid: String) -> String { uid.filter { !$0.isWhitespace && $0 != ":" && $0 != "-" }.uppercased() }
        var familiesByUID: [String: Set<SavedTag.ScanFamily?>] = [:]
        for tag in tags { familiesByUID[uidKey(tag.uid), default: []].insert(tag.scanFamily) }
        var identifiers = Set(tags.map(\.id))
        var additions: [SavedTag] = []
        for var item in items {
            try Task.checkCancellation()
            let key = uidKey(item.uid)
            guard !key.isEmpty else { continue }
            if let known = familiesByUID[key],
               item.scanFamily == nil || known.contains(nil) || known.contains(item.scanFamily) {
                continue
            }
            guard identifiers.insert(item.id).inserted else { continue }
            familiesByUID[key, default: []].insert(item.scanFamily)
            trimAnnotations(of: &item)
            additions.append(item)
            guard tags.count + additions.count <= SavedTagStore.maximumRecords else {
                throw failure(PM5StorageError.invalidRecords)
            }
        }
        return try commitTags(additions.isEmpty ? tags : additions + tags)
    }

    private func trimAnnotations(of tag: inout SavedTag) {
        tag.collection = PM5VaultMetadata.trimmed(tag.collection)
        tag.notes = PM5VaultMetadata.trimmed(tag.notes)
    }

    func deleteTags(ids: Set<UUID>) throws -> Snapshot {
        try commitTags(tags.filter { !ids.contains($0.id) })
    }

    func addDump(_ dump: SavedDump) throws -> Snapshot {
        var dump = dump
        dump.collection = PM5VaultMetadata.trimmed(dump.collection)
        return try commitDumps([dump] + dumps)
    }

    func updateDump(_ item: SavedDump) throws -> Snapshot {
        try requireDumpsLoaded()
        guard let index = dumps.firstIndex(where: { $0.id == item.id }) else { throw failure(EditError.recordMissing) }
        var updated = dumps
        updated[index].name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].notes = item.notes.trimmingCharacters(in: .whitespacesAndNewlines)
        updated[index].collection = PM5VaultMetadata.trimmed(item.collection)
        updated[index].photoJPEG = item.photoJPEG
        return try commitDumps(updated)
    }

    private enum EditError: LocalizedError {
        case recordMissing
        var errorDescription: String? { "This record is no longer in the vault." }
    }

    private func requireTagsLoaded() throws {
        guard tagsLoaded, tagError == nil else { throw failure(PM5StorageError.loadRequired) }
    }

    private func requireDumpsLoaded() throws {
        guard dumpsLoaded, dumpError == nil else { throw failure(PM5StorageError.loadRequired) }
    }

    func deleteDumps(ids: Set<UUID>) throws -> Snapshot {
        try commitDumps(dumps.filter { !ids.contains($0.id) })
    }

    private func commitTags(_ updated: [SavedTag]) throws -> Snapshot {
        do {
            try Task.checkCancellation()
            guard tagsLoaded, tagError == nil else { throw PM5StorageError.loadRequired }
            try tagStore.save(updated)
            tags = updated
            return snapshot()
        } catch {
            if error is CancellationError { throw error }
            if !isValidationRejection(error) {
                tagError = "Tag vault could not be saved: \(error.localizedDescription)"
            }
            throw failure(error)
        }
    }

    private func commitDumps(_ updated: [SavedDump]) throws -> Snapshot {
        do {
            try Task.checkCancellation()
            guard dumpsLoaded, dumpError == nil else { throw PM5StorageError.loadRequired }
            // save() returns only after protected atomic replacement and fsync.
            // Never publish the candidate array before that succeeds.
            try dumpStore.save(updated)
            dumps = updated
            return snapshot()
        } catch {
            if error is CancellationError { throw error }
            if !isValidationRejection(error) {
                dumpError = "Memory vault could not be saved: \(error.localizedDescription)"
            }
            throw failure(error)
        }
    }

    // Candidate validation happens before replacement. Rejecting a candidate
    // does not invalidate the last loaded snapshot or prevent freeing space.
    // Keep existing health errors until a successful explicit reload.
    private func isValidationRejection(_ error: Error) -> Bool {
        guard let error = error as? PM5StorageError else { return false }
        switch error {
        case .invalidRecords, .fileTooLarge, .invalidLimit: return true
        case .loadRequired, .changedOnDisk, .notRegularFile: return false
        }
    }

    func importDump(from url: URL) throws -> ImportedDump {
        do {
            try Task.checkCancellation()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let maximumBytes = url.lastPathComponent.lowercased().hasSuffix(".json")
                ? PM5ArchiveStore.maximumImportBytes : PM5ArchiveStore.maximumDumpBytes
            let bytes = try PM5BoundedFile.read(from: url, maximumBytes: maximumBytes)
            let dump = try dumpStore.importFile(bytes, filename: url.lastPathComponent)
            return ImportedDump(dump: dump, snapshot: try addDump(dump))
        } catch { throw failure(error) }
    }

    func exportDump(_ dump: SavedDump, json: Bool) throws -> Data {
        try Task.checkCancellation()
        return json ? try JSONEncoder().encode(dump) : dump.bytes
    }

    func exportVaultBackup(password: String) throws -> Data {
        try Task.checkCancellation()
        try requireTagsLoaded()
        try requireDumpsLoaded()
        return try PM5VaultBackup.seal(.init(tags: tags, dumps: dumps), password: password)
    }

    struct RestoredBackup: Sendable {
        let snapshot: Snapshot
        let summary: PM5VaultBackup.RestoreSummary
    }

    func restoreVaultBackup(from url: URL, password: String) throws -> RestoredBackup {
        do {
            try Task.checkCancellation()
            try requireTagsLoaded()
            try requireDumpsLoaded()
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            let file = try PM5BoundedFile.read(from: url, maximumBytes: PM5VaultBackup.maximumFileBytes)
            let contents = try PM5VaultBackup.open(file, password: password)
            do {
                try SavedTagStore.validate(contents.tags)
                try PM5ArchiveStore.validate(contents.dumps)
            } catch {
                throw PM5VaultBackup.BackupError.invalidContents
            }

            let tagMerge = PM5VaultBackup.merge(contents.tags, into: tags)
            let dumpMerge = PM5VaultBackup.merge(contents.dumps, into: dumps)
            let updatedTags = tagMerge.additions.isEmpty ? tags : tagMerge.additions + tags
            let updatedDumps = dumpMerge.additions.isEmpty ? dumps : dumpMerge.additions + dumps
            if !tagMerge.additions.isEmpty { try SavedTagStore.preflight(updatedTags) }
            if !dumpMerge.additions.isEmpty { try PM5ArchiveStore.preflight(updatedDumps) }
            try Task.checkCancellation()

            // Both capacity checks happen before either file can change. Each
            // commit is additive and atomic on its own: never overwrite a local
            // record or attempt a destructive rollback of a successful write.
            if !tagMerge.additions.isEmpty { _ = try commitTags(updatedTags) }
            if !dumpMerge.additions.isEmpty {
                do { _ = try commitDumps(updatedDumps) }
                catch {
                    guard !tagMerge.additions.isEmpty else { throw error }
                    let retry = dumpError == nil ? "Retry the same backup." : "Reload the vault and retry the same backup."
                    let message = "Tags were added, but memory dumps could not be saved. \(retry) \(error.localizedDescription)"
                    throw Failure(message: message, snapshot: snapshot())
                }
            }
            let summary = PM5VaultBackup.RestoreSummary(tagsAdded: tagMerge.additions.count,
                                                        dumpsAdded: dumpMerge.additions.count,
                                                        alreadyPresent: tagMerge.same + dumpMerge.same,
                                                        conflicts: tagMerge.conflicts + dumpMerge.conflicts)
            return RestoredBackup(snapshot: snapshot(), summary: summary)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw failure(error)
        }
    }

    static let maximumOSImageBytes = 4 * 1024 * 1024

    func importOSImage(from url: URL) throws -> (image: PM5OSImage, sha256: String) {
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        return try Self.validateOSImage(PM5BoundedFile.read(from: url, maximumBytes: Self.maximumOSImageBytes))
    }

    static func validateOSImage(_ bytes: Data) throws -> (image: PM5OSImage, sha256: String) {
        // Only export-os adds this trailer, using the BWM-enabled build record.
        // Never pass the trailer to the ELF parser or count it in the displayed digest.
        let marker = Data("PM5-BWM-OS-v1\0".utf8)
        let elf = bytes.dropLast(marker.count + SHA256.Digest.byteCount)
        let invalid = PM5FeatureError.invalidResponse("Choose the wireless PM5 OS file from PM5 Desktop or ./update.py export-os.")
        guard bytes.dropFirst(elf.count).starts(with: marker) else { throw invalid }
        let digest = SHA256.hash(data: elf)
        guard bytes.suffix(SHA256.Digest.byteCount).elementsEqual(digest) else { throw invalid }
        return (try PM5OSImage(elf: elf), digest.map { String(format: "%02x", $0) }.joined())
    }
    func importFirmware(from url: URL) throws -> PM5ImportedFirmware {
        try Task.checkCancellation()
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let bytes = try PM5BoundedFile.read(from: url, maximumBytes: PM5BWMFirmware.maximumImageBytes)
        let image = try PM5BWMFirmware.Image(bytes: bytes)
        let sha256 = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return PM5ImportedFirmware(image: image, sha256: sha256)
    }

    private func failure(_ error: Error) -> Failure {
        if let failure = error as? Failure { return failure }
        return Failure(message: error.localizedDescription, snapshot: snapshot())
    }

    private func snapshot() -> Snapshot {
        version &+= 1
        return Snapshot(version: version, tags: tags, dumps: dumps,
                        tagError: tagError, dumpError: dumpError)
    }
}
