import Foundation
import CryptoKit

/// Protected, bounded recovery metadata. No credentials or captured tag bytes.
/// Mutations never suspend between inspecting and committing the current state.
actor PM5RecoveryJournal {
    enum Phase: String, Sendable, Codable { case uploading, finalizing, acknowledged }
    struct OTAEntry: Sendable, Equatable, Codable {
        let record: PM5FirmwareUploadRecord
        var phase: Phase
        var status: PM5FirmwareUpdateState.VerificationStatus
    }
    struct OSFlashEntry: Sendable, Equatable, Codable {
        enum Phase: String, Sendable, Codable { case entering, writing, verified }
        let id: UUID
        let filename: String
        let imageLabel: String
        let imageSHA256: String
        let expectedOSLine: String
        let device: PM5DeviceContext
        let startedAt: Date
        var phase: Phase
    }
    struct RFMarker: Sendable, Equatable, Codable {
        let id: UUID
        let context: PM5DeviceContext
        let startedAt: Date
    }
    struct Document: Sendable, Equatable, Codable {
        var schemaVersion = 1
        var rfMarkers: [RFMarker] = []
        var rfContexts: [PM5DeviceContext] { rfMarkers.map(\.context) }
        func rfToken(for context: PM5DeviceContext) -> UUID? { rfMarkers.first { $0.context == context }?.id }
        var ota: OTAEntry?
        var previousOTA: OTAEntry?
        // Optional for backwards-compatible decoding of existing schema-1 files.
        var osFlash: OSFlashEntry?
        // An endpoint is not a hardware identity. Once a device might hold a
        // private trace, only a capture in the current connection is trusted.
        var sessionOnlyTraces: Bool?
        var resetID: UUID?
        var requiresFreshValidation: Bool { resetID != nil }
    }
    struct Snapshot: Sendable {
        let version: UInt64
        let document: Document
    }
    enum JournalError: LocalizedError {
        case needsReload, unsupportedSchema, invalidMetadata, physicalStopRequired, inspectionRequired, journalReadable, quarantineLimit, rfCapacityReached, staleRFRecord, damaged
        var errorDescription: String? {
            switch self {
            case .rfCapacityReached: return "The RF recovery journal is full. Resolve an existing recovery record before starting RF on another device."
            case .staleRFRecord: return "This RF recovery record has changed or was already resolved. Review the current records before confirming physical shutdown."
            case .needsReload: return "Recovery journal must be loaded successfully before device operations. Existing data was preserved."
            case .unsupportedSchema: return "Recovery journal format is unsupported. Existing data was preserved."
            case .invalidMetadata: return "Recovery journal metadata is invalid or exceeds its limits. Existing data was preserved."
            case .physicalStopRequired: return "Confirm that all affected PM5 devices have been stopped or powered off before replacing recovery metadata."
            case .inspectionRequired: return "Inspect the damaged journal again before recovering it."
            case .journalReadable: return "The journal is readable. Retry loading it instead of replacing it."
            case .quarantineLimit: return "The recovery archive limit was reached. Existing evidence was preserved."
            case .damaged: return "The recovery journal is missing although one was created on this device. Existing recovery data may have been lost; inspect and replace it before device operations."
            }
        }
    }
    private struct Fingerprint: Sendable, Equatable {
        let inode: UInt64
        let device: UInt64
        let size: UInt64
        let modified: Date?
        let digest: String?
    }
    struct RecoveryInspection: Sendable, Identifiable, Equatable {
        let id: UUID
        let byteCount: UInt64
        /// True when the journal file is gone but its creation marker proves one existed.
        let sourceMissing: Bool
    }
    struct RecoveryResult: Sendable {
        let snapshot: Snapshot
        /// Nil when no original file existed to quarantine.
        let quarantineFilename: String?
    }
    /// The fingerprint is nil for an inspection of a missing source file.
    private var inspected: (RecoveryInspection, URL, Fingerprint?)?
    private var loadedResetStamp: Fingerprint?
    private var lastQuarantine: URL?
    static let maximumEvidenceBytes = 1024 * 1024
    private let location: @Sendable () throws -> URL
    private let writer: @Sendable (Data, URL) throws -> Void
    private var document: Document?
    private var blocked = true
    private var revision: UInt64 = 0
    private var loadedURL: URL?
    private var loadedBytes: Data?
    static let maximumBytes = 64 * 1024
    private var creationMarkerPresent = false

    init(location: @escaping @Sendable () throws -> URL = { try PM5SecureStorage.fileURL(named: "pm5-recovery.json") },
         writer: @escaping @Sendable (Data, URL) throws -> Void = { try PM5SecureStorage.save($0, to: $1) }) {
        self.location = location
        self.writer = writer
    }

    func load() throws -> Snapshot {
        blocked = true
        let url = try location()
        let bytes = try PM5BoundedFile.readIfPresent(from: url, maximumBytes: Self.maximumBytes)
        // A created journal that later vanished is data loss, not a first run;
        // the creation sentinel written beside the first commit proves it.
        if bytes == nil, try fingerprintIfPresent(creationMarkerURL(for: url)) != nil {
            throw JournalError.damaged
        }
        var candidate = try bytes.map { try JSONDecoder().decode(Document.self, from: $0) } ?? Document()
        let marker = resetMarkerURL(for: url)
        loadedResetStamp = try fingerprintIfPresent(marker)
        creationMarkerPresent = try fingerprintIfPresent(creationMarkerURL(for: url)) != nil
        if let stamp = loadedResetStamp { candidate.resetID = try resetIdentifier(marker, stamp: stamp) }
        try validate(candidate)
        document = candidate
        loadedURL = url
        loadedBytes = bytes
        blocked = false
        return snapshot(candidate)
    }

    func restrictDeviceTraces() throws -> Snapshot {
        try commit { $0.sessionOnlyTraces = true }
    }

    func requireRFRecovery(_ context: PM5DeviceContext) throws -> Snapshot {
        try commit {
            guard $0.rfToken(for: context) != nil || $0.rfMarkers.count < 16 else {
                throw JournalError.rfCapacityReached
            }
            $0.rfMarkers.removeAll { $0.context == context }
            $0.rfMarkers.append(RFMarker(id: UUID(), context: context, startedAt: Date()))
        }
    }
    func confirmRFShutdown(_ context: PM5DeviceContext) throws -> Snapshot {
        try commit { $0.rfMarkers.removeAll { $0.context == context } }
    }
    func confirmRFShutdown(_ context: PM5DeviceContext, token: UUID) throws -> Snapshot {
        try commit { $0.rfMarkers.removeAll { $0.context == context && $0.id == token } }
    }
    /// Physical shutdown is an explicit user assertion, not a device acknowledgement.
    /// The captured marker ID prevents an old confirmation from clearing a later activation.
    func resolveOrphanedRFMarker(id: UUID, physicalStopConfirmed: Bool) throws -> Snapshot {
        guard physicalStopConfirmed else { throw JournalError.physicalStopRequired }
        return try commit {
            guard $0.rfMarkers.contains(where: { $0.id == id }) else { throw JournalError.staleRFRecord }
            $0.rfMarkers.removeAll { $0.id == id }
            // Keep an existing reset token (including a corruption-recovery sidecar)
            // so it remains consistent across reload. This transaction is atomic.
            if $0.resetID == nil { $0.resetID = UUID() }
        }
    }
    func startOSFlash(_ entry: OSFlashEntry) throws -> Snapshot {
        try commit { $0.osFlash = entry }
    }
    func setOSFlashPhase(id: UUID, phase: OSFlashEntry.Phase) throws -> Snapshot {
        try commit { if $0.osFlash?.id == id { $0.osFlash?.phase = phase } }
    }
    func clearOSFlash(id: UUID) throws -> Snapshot {
        try commit { if $0.osFlash?.id == id { $0.osFlash = nil } }
    }

    func startUpload(_ record: PM5FirmwareUploadRecord) throws -> Snapshot {
        try commit {
            $0.previousOTA = $0.ota
            $0.ota = OTAEntry(record: record, phase: .uploading, status: .awaitingVersion)
        }
    }
    func markFinalizing(id: UUID) throws -> Snapshot {
        try commit { if $0.ota?.record.id == id { $0.ota?.phase = .finalizing } }
    }
    func acknowledgeUpload(id: UUID) throws -> Snapshot {
        try commit {
            if $0.ota?.record.id == id {
                $0.ota?.phase = .acknowledged
                // Retain a superseded receipt that never resolved; acknowledging
                // the newer upload must not erase the older unresolved attempt.
                if $0.previousOTA == nil || $0.previousOTA?.phase == .acknowledged { $0.previousOTA = nil }
            }
        }
    }
    func rejectUpload(id: UUID) throws -> Snapshot {
        try commit {
            if $0.ota?.record.id == id {
                $0.ota = $0.previousOTA
                $0.previousOTA = nil
            }
        }
    }
    func setVerification(id: UUID, status: PM5FirmwareUpdateState.VerificationStatus) throws -> Snapshot {
        try commit { if $0.ota?.record.id == id { $0.ota?.status = status } }
    }

    /// Inspection/export never clears a failed load or changes the source file.
    func inspectDamagedJournal() throws -> RecoveryInspection {
        guard blocked else { throw JournalError.journalReadable }
        let url = try location()
        guard let stamp = try fingerprintIfPresent(url) else {
            // A vanished journal can be replaced only when the creation
            // sentinel proves one existed; otherwise this is a readable first run.
            guard try fingerprintIfPresent(creationMarkerURL(for: url)) != nil else { throw JournalError.journalReadable }
            let inspection = RecoveryInspection(id: UUID(), byteCount: 0, sourceMissing: true)
            inspected = (inspection, url, nil)
            return inspection
        }
        if stamp.size <= Self.maximumBytes {
            let data = try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumBytes)
            if isValidDocument(data) { throw JournalError.journalReadable }
        }
        let inspection = RecoveryInspection(id: UUID(), byteCount: stamp.size, sourceMissing: false)
        inspected = (inspection, url, stamp)
        return inspection
    }

    func recoverDamagedJournal(inspectionID: UUID, physicalStopConfirmed: Bool) throws -> RecoveryResult {
        guard physicalStopConfirmed else { throw JournalError.physicalStopRequired }
        guard blocked, let (inspection, url, stamp) = inspected, inspection.id == inspectionID else {
            throw JournalError.inspectionRequired
        }
        // A missing source has a nil stamp; a file appearing since the inspection is a change on disk.
        guard try location() == url, try fingerprintIfPresent(url) == stamp else { throw PM5StorageError.changedOnDisk }
        let marker = resetMarkerURL(for: url)
        let reset: UUID
        var quarantineFilename: String?
        if stamp != nil {
            let directory = quarantineDirectory(for: url)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try PM5SecureStorage.protect(directory)
            let archives = try quarantineFiles(for: url)
            guard archives.count < 32 else { throw JournalError.quarantineLimit }
            try PM5SecureStorage.protect(url)
            reset = UUID()
            // The reset marker is committed BEFORE moving the source, and the
            // creation sentinel after the replacement lands: either a crash in the
            // gap or a later deletion of the active journal is detected as damage
            // instead of reading as a clean first installation.
            try writer(Data(reset.uuidString.utf8), marker)
            loadedResetStamp = try fingerprint(marker)
            let name = url.lastPathComponent + "-" + String(UInt64(Date().timeIntervalSince1970 * 1_000_000)) + "-" + reset.uuidString + ".damaged"
            let archive = directory.appendingPathComponent(name)
            try FileManager.default.moveItem(at: url, to: archive)
            lastQuarantine = archive
            quarantineFilename = name
        } else if let existing = try fingerprintIfPresent(marker) {
            // An earlier recovery already quarantined the original under this
            // token; keep it so that evidence stays associated after relaunch.
            reset = try resetIdentifier(marker, stamp: existing)
            loadedResetStamp = existing
        } else {
            reset = UUID()
            try writer(Data(reset.uuidString.utf8), marker)
            loadedResetStamp = try fingerprint(marker)
        }
        inspected = nil
        var replacement = Document()
        replacement.resetID = reset
        let data = try JSONEncoder().encode(replacement)
        try writer(data, url)
        // The sentinel is an implementation detail of this store, not journal
        // data; bypass any injected writer so failure simulation stays scoped.
        try PM5SecureStorage.save(Data("created".utf8), to: creationMarkerURL(for: url))
        creationMarkerPresent = true
        guard try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumBytes) == data else {
            throw PM5StorageError.changedOnDisk
        }
        document = replacement
        loadedURL = url
        loadedBytes = data
        blocked = false
        return RecoveryResult(snapshot: snapshot(replacement), quarantineFilename: quarantineFilename)
    }

    func exportRecoveryEvidence() throws -> Data {
        let url = try location()
        let source: URL
        if let inspection = inspected, inspection.2 != nil {
            // An explicit new inspection selects its source, even if a previous
            // recovery left older evidence behind. A missing source has nothing to export.
            source = inspection.1
        } else if let preserved = lastQuarantine {
            source = preserved
        } else if let preserved = try pendingRecoveryEvidence(for: url) {
            source = preserved
        } else if blocked, try fingerprintIfPresent(url) != nil {
            source = url
        } else if let preserved = try quarantineFiles(for: url).last {
            source = preserved
        } else { throw JournalError.inspectionRequired }
        _ = try fingerprint(source)
        return try PM5BoundedFile.read(from: source, maximumBytes: Self.maximumEvidenceBytes)
    }

    private func pendingRecoveryEvidence(for url: URL) throws -> URL? {
        let marker = resetMarkerURL(for: url)
        guard let stamp = try fingerprintIfPresent(marker), stamp.size <= 1024,
              let id = UUID(uuidString: String(decoding: try PM5BoundedFile.read(from: marker, maximumBytes: 1024), as: UTF8.self)) else { return nil }
        // The reset token is written before the move, and also names the archive.
        // It identifies original evidence after relaunch even if replacement is corrupt.
        return try quarantineFiles(for: url).first {
            $0.lastPathComponent.hasSuffix("-" + id.uuidString + ".damaged")
        }
    }

    func confirmFreshValidation(resetID: UUID) throws -> Snapshot {
        guard document?.resetID == resetID else {
            guard !blocked, let document else { throw JournalError.needsReload }
            return snapshot(document)
        }
        let url = try location(), marker = resetMarkerURL(for: url)
        guard try fingerprintIfPresent(marker) == loadedResetStamp else {
            blocked = true
            throw PM5StorageError.changedOnDisk
        }
        _ = try commit {
            $0.sessionOnlyTraces = true
            $0.resetID = nil
        }
        do {
            guard try fingerprintIfPresent(marker) == loadedResetStamp else { throw PM5StorageError.changedOnDisk }
            if loadedResetStamp != nil { try FileManager.default.removeItem(at: marker) }
            loadedResetStamp = nil
            return snapshot(document!)
        } catch { blocked = true; throw error }
    }

    private func resetMarkerURL(for url: URL) -> URL { url.appendingPathExtension("revalidation-required") }
    private func creationMarkerURL(for url: URL) -> URL { url.appendingPathExtension("created") }
    private func quarantineDirectory(for url: URL) -> URL {
        url.deletingLastPathComponent().appendingPathComponent("RecoveryQuarantine", isDirectory: true)
    }
    private func quarantineFiles(for url: URL) throws -> [URL] {
        let directory = quarantineDirectory(for: url)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent.hasPrefix(url.lastPathComponent + "-") && $0.pathExtension == "damaged" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    private func fingerprintIfPresent(_ url: URL) throws -> Fingerprint? {
        do { return try fingerprint(url) }
        catch {
            let error = error as NSError
            if error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError { return nil }
            if error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
            throw error
        }
    }
    private func fingerprint(_ url: URL) throws -> Fingerprint {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular else { throw PM5StorageError.notRegularFile }
        let size = (attributes[.size] as? NSNumber)?.uint64Value ?? 0
        let digest = size <= Self.maximumEvidenceBytes
            ? SHA256.hash(data: try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumEvidenceBytes)).map { String(format: "%02x", $0) }.joined()
            : nil
        let after = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (after[.size] as? NSNumber)?.uint64Value == size,
              after[.modificationDate] as? Date == attributes[.modificationDate] as? Date,
              (after[.systemFileNumber] as? NSNumber) == (attributes[.systemFileNumber] as? NSNumber) else {
            throw PM5StorageError.changedOnDisk
        }
        return Fingerprint(inode: (attributes[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0,
            device: (attributes[.systemNumber] as? NSNumber)?.uint64Value ?? 0, size: size,
            modified: attributes[.modificationDate] as? Date, digest: digest)
    }
    private func resetIdentifier(_ marker: URL, stamp: Fingerprint) throws -> UUID {
        if stamp.size <= 1024,
           let id = UUID(uuidString: String(decoding: try PM5BoundedFile.read(from: marker, maximumBytes: 1024), as: UTF8.self)) { return id }
        // The marker's presence is conservative even if its contents are damaged.
        // Derive a stable token from its bounded fingerprint; never assume clean.
        let digest = Array(SHA256.hash(data: Data(String(describing: stamp).utf8)))
        var bytes: uuid_t = (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
        withUnsafeMutableBytes(of: &bytes) { $0.copyBytes(from: digest.prefix(16)) }
        return UUID(uuid: bytes)
    }
    private func isValidDocument(_ bytes: Data) -> Bool {
        do { try validate(JSONDecoder().decode(Document.self, from: bytes)); return true }
        catch { return false }
    }

    private func commit(_ change: (inout Document) throws -> Void) throws -> Snapshot {
        try Task.checkCancellation()
        guard !blocked, let current = document, let url = loadedURL else { throw JournalError.needsReload }
        var candidate = current
        try change(&candidate)
        try validate(candidate)
        do {
            let creating = loadedBytes == nil
            guard try location() == url,
                  try PM5BoundedFile.readIfPresent(from: url, maximumBytes: Self.maximumBytes) == loadedBytes else {
                throw PM5StorageError.changedOnDisk
            }
            guard candidate != current else { return snapshot(current) }
            let bytes = try JSONEncoder().encode(candidate)
            guard bytes.count <= Self.maximumBytes else { throw JournalError.invalidMetadata }
            try writer(bytes, url)
            // A writer may have committed before failing inspection; do not use
            // an uncertain state until an explicit reload succeeds.
            blocked = true
            guard try PM5BoundedFile.read(from: url, maximumBytes: Self.maximumBytes) == bytes else {
                throw PM5StorageError.changedOnDisk
            }
            document = candidate
            loadedBytes = bytes
            // The first successful commit that creates the journal file also
            // records a creation sentinel so a later deletion cannot read as a
            // clean first installation.
            if creating || !creationMarkerPresent {
                try PM5SecureStorage.save(Data("created".utf8), to: creationMarkerURL(for: url))
                creationMarkerPresent = true
            }
            blocked = false
            return snapshot(candidate)
        } catch {
            blocked = true
            throw error
        }
    }

    private func snapshot(_ value: Document) -> Snapshot {
        revision &+= 1
        return Snapshot(version: revision, document: value)
    }

    private func validate(_ value: Document) throws {
        guard value.schemaVersion == 1 else { throw JournalError.unsupportedSchema }
        guard value.rfContexts.count <= 16, Set(value.rfContexts.map { "\($0.transport)\n\($0.endpoint)" }).count == value.rfContexts.count else {
            throw JournalError.invalidMetadata
        }
        for marker in value.rfMarkers {
            try validate(marker.context)
            guard marker.startedAt.timeIntervalSinceReferenceDate.isFinite else { throw JournalError.invalidMetadata }
        }
        if let entry = value.osFlash {
            try validate(entry.device)
            try validateImage(filename: entry.filename, label: entry.imageLabel, hash: entry.imageSHA256, date: entry.startedAt)
            guard (1...256).contains(entry.expectedOSLine.utf8.count) else { throw JournalError.invalidMetadata }
        }
        for entry in [value.ota, value.previousOTA].compactMap({ $0 }) {
            let record = entry.record
            try validate(record.device)
            try validateImage(filename: record.filename, label: record.imageVersion, hash: record.imageSHA256, date: record.startedAt)
        }
    }
    private func validateImage(filename: String, label: String, hash: String, date: Date) throws {
        guard (1...1024).contains(filename.utf8.count), label.utf8.count <= 128, hash.utf8.count == 64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              date.timeIntervalSinceReferenceDate.isFinite else { throw JournalError.invalidMetadata }
    }
    private func validate(_ context: PM5DeviceContext) throws {
        guard ["Bluetooth", "Wi-Fi"].contains(context.transport),
              !context.endpoint.isEmpty, context.endpoint.utf8.count <= 256 else { throw JournalError.invalidMetadata }
    }
}
