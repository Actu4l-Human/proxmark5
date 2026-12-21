import CommonCrypto
import CryptoKit
import Foundation
import Security

/// A v1 file is magic, a one-byte format version, a 16-byte salt, then
/// CryptoKit's AES-GCM combined representation (nonce, ciphertext, tag).
/// The full header is authenticated and determines fixed KDF parameters.
enum PM5VaultBackup {
    private static let magic = Data("PM5VAULT".utf8)
    private static let version: UInt8 = 1
    private static let saltBytes = 16
    private static let headerBytes = magic.count + 1 + saltBytes
    private static let gcmOverheadBytes = 12 + 16
    private static let maximumPlaintextBytes = SavedTagStore.maximumEncodedBytes
        + PM5ArchiveStore.maximumEncodedBytes + 1024
    static let maximumFileBytes = headerBytes + maximumPlaintextBytes + gcmOverheadBytes
    static let minimumPasswordLength = 12
    static let maximumPasswordBytes = 1024

    struct Contents: Codable {
        private enum CodingKeys: String, CodingKey { case tags, dumps }
        let tags: [SavedTag]
        let dumps: [SavedDump]

        init(tags: [SavedTag], dumps: [SavedDump]) {
            self.tags = tags
            self.dumps = dumps
        }

        init(from decoder: Decoder) throws {
            let root = try decoder.container(keyedBy: CodingKeys.self)
            tags = try Self.readRecords(root.nestedUnkeyedContainer(forKey: .tags), maximum: SavedTagStore.maximumRecords)
            dumps = try Self.readRecords(root.nestedUnkeyedContainer(forKey: .dumps), maximum: PM5ArchiveStore.maximumRecords)
        }

        private static func readRecords<Record: Decodable>(
            _ records: UnkeyedDecodingContainer, maximum: Int
        ) throws -> [Record] {
            var records = records
            let count = records.count ?? 0
            guard count <= maximum else { throw BackupError.invalidContents }
            var result: [Record] = []
            result.reserveCapacity(count)
            while !records.isAtEnd {
                guard result.count < maximum else { throw BackupError.invalidContents }
                result.append(try records.decode(Record.self))
            }
            return result
        }
    }

    struct RestoreSummary: Sendable {
        let tagsAdded: Int
        let dumpsAdded: Int
        let alreadyPresent: Int
        let conflicts: Int

        var message: String {
            let counts = "Added \(tagsAdded) tags and \(dumpsAdded) memory dumps; \(alreadyPresent) already present."
            if conflicts == 0 { return counts }
            return counts + " Skipped \(conflicts) conflicts: local versions were kept. Backup versions remain in the file."
        }
    }

    enum BackupError: LocalizedError {
        case passwordRequirements, invalidFormat, unsupportedVersion, authenticationFailed, encryptionFailed, invalidContents

        var errorDescription: String? {
            switch self {
            case .passwordRequirements:
                return "Choose a backup passphrase of at least 12 characters and up to 1,024 UTF-8 bytes."
            case .invalidFormat: return "This is not a PM5 encrypted vault backup or it is incomplete."
            case .unsupportedVersion: return "This encrypted vault backup uses an unsupported format version."
            case .authenticationFailed: return "The passphrase is incorrect or the backup has been damaged."
            case .encryptionFailed: return "The vault backup could not be encrypted."
            case .invalidContents:
                return "The backup contains invalid or oversized vault records. Nothing was added."
            }
        }
    }

    static func seal(_ contents: Contents, password: String) throws -> Data {
        guard password.count >= minimumPasswordLength, password.utf8.count <= maximumPasswordBytes,
              !password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw BackupError.passwordRequirements
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var plaintext = try encoder.encode(contents)
        defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
        guard plaintext.count <= maximumPlaintextBytes else { throw BackupError.invalidContents }
        var salt = Data(count: saltBytes)
        let result = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }
        guard result == errSecSuccess else { throw BackupError.encryptionFailed }
        var header = magic
        header.append(version)
        header.append(salt)
        let key = try deriveKey(password: password, salt: salt)
        try Task.checkCancellation()
        guard let encrypted = try AES.GCM.seal(plaintext, using: key, authenticating: header).combined else {
            throw BackupError.encryptionFailed
        }
        header.append(encrypted)
        return header
    }

    static func open(_ file: Data, password: String) throws -> Contents {
        guard file.count > headerBytes + gcmOverheadBytes, file.count <= maximumFileBytes,
              file.starts(with: magic) else { throw BackupError.invalidFormat }
        guard file[file.startIndex + magic.count] == version else { throw BackupError.unsupportedVersion }
        guard !password.isEmpty, password.utf8.count <= maximumPasswordBytes else {
            throw BackupError.authenticationFailed
        }
        let header = file.prefix(headerBytes)
        let key = try deriveKey(password: password, salt: header.suffix(saltBytes))
        try Task.checkCancellation()
        var plaintext: Data
        do {
            let box = try AES.GCM.SealedBox(combined: file.dropFirst(headerBytes))
            plaintext = try AES.GCM.open(box, using: key, authenticating: header)
        } catch {
            throw BackupError.authenticationFailed
        }
        defer { plaintext.resetBytes(in: plaintext.startIndex..<plaintext.endIndex) }
        do {
            return try JSONDecoder().decode(Contents.self, from: plaintext)
        } catch {
            throw BackupError.invalidContents
        }
    }

    static func merge<Record: Equatable & Identifiable>(_ incoming: [Record], into existing: [Record])
        -> (additions: [Record], same: Int, conflicts: Int) {
        let local = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })
        var additions: [Record] = []
        var same = 0
        var conflicts = 0
        for record in incoming {
            if let current = local[record.id] {
                if current == record { same += 1 } else { conflicts += 1 }
            } else {
                additions.append(record)
            }
        }
        return (additions, same, conflicts)
    }

    private static func deriveKey(password: String, salt: Data) throws -> SymmetricKey {
        let length = password.utf8.count
        var derived = Data(count: 32)
        defer { derived.resetBytes(in: derived.startIndex..<derived.endIndex) }
        let status = derived.withUnsafeMutableBytes { output in
            salt.withUnsafeBytes { saltBytes in
                password.withCString { passwordBytes in
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), passwordBytes, length,
                                         saltBytes.bindMemory(to: UInt8.self).baseAddress!, saltBytes.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                                         output.bindMemory(to: UInt8.self).baseAddress!, output.count)
                }
            }
        }
        guard status == kCCSuccess else { throw BackupError.encryptionFailed }
        return SymmetricKey(data: derived)
    }
}

enum PM5VaultMetadata {
    static let maximumCollectionBytes = 80
    static let maximumTagNotesBytes = 2048
    static let maximumPhotoBytes = 256 * 1024
    private static let maximumPhotosPerVaultBytes = 2 * 1024 * 1024

    static func trimmed(_ value: String?) -> String? {
        guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    static func isValid(_ value: String?, maximumBytes: Int) -> Bool {
        guard let value else { return true }
        return value.utf8.count <= maximumBytes && trimmed(value) == value
    }

    static func validatePhoto(_ photo: Data?, totalBytes: inout Int, checked: inout Set<Data>) throws {
        guard let photo else { return }
        totalBytes += photo.count
        guard photo.count <= maximumPhotoBytes, totalBytes <= maximumPhotosPerVaultBytes,
              !checked.insert(photo).inserted || PM5VaultPhoto.isValidJPEG(photo) else {
            throw PM5StorageError.invalidRecords
        }
    }

    static func validateEncodedSize<T: Encodable>(_ records: [T], maximumBytes: Int) throws {
        guard try JSONEncoder().encode(records).count <= maximumBytes else {
            throw PM5StorageError.fileTooLarge(maximumBytes: maximumBytes)
        }
    }
}
