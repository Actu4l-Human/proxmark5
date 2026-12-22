import CryptoKit
import Darwin
import Foundation

enum BoundedFile {
    static func read(_ url: URL, limit: Int) throws -> Data {
        let descriptor = url.withUnsafeFileSystemRepresentation { path -> Int32 in
            guard let path else { return -1 }
            return Darwin.open(path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        }
        guard descriptor >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_size >= 0, info.st_size <= limit else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var data = Data()
        data.reserveCapacity(Int(info.st_size))
        while let chunk = try handle.read(upToCount: min(65_536, limit + 1 - data.count)), !chunk.isEmpty {
            data.append(chunk)
            guard data.count <= limit else { throw CocoaError(.fileReadTooLarge) }
        }
        return data
    }

    static func hexDigest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

public struct UpdaterCheckout: Equatable, Sendable {
    public let root: URL
    public let directory: URL
    private let fingerprints: [String]

    private static let files = ["update.py", "pm5usb.py", "upstream.json"]
    var script: URL { directory.appendingPathComponent(Self.files[0]) }
    var wirelessExport: URL { directory.appendingPathComponent("state/wireless/fullimage.elf") }
    var fpga: URL { directory.appendingPathComponent("sources/pm5/client/resources/fpga_pm5.bin") }

    public static func validate(_ selected: URL) throws -> Self {
        guard selected.isFileURL else { throw DesktopError.invalidCheckout }
        let root = selected.standardizedFileURL.resolvingSymlinksInPath()
        let directory = root.appendingPathComponent("PM5-Updates", isDirectory: true)
        guard (try? root.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true,
              directory.resolvingSymlinksInPath().path == directory.path else { throw DesktopError.invalidCheckout }
        do {
            let fingerprints = try files.map { file in
                let bytes = try BoundedFile.read(directory.appendingPathComponent(file), limit: 1_048_576)
                guard !bytes.isEmpty else { throw DesktopError.invalidCheckout }
                return BoundedFile.hexDigest(bytes)
            }
            return Self(root: root, directory: directory, fingerprints: fingerprints)
        } catch {
            throw DesktopError.invalidCheckout
        }
    }

    func assertUnchanged() throws {
        guard (try? Self.validate(root)) == self else { throw DesktopError.checkoutChanged }
    }

    func readArtifact(_ url: URL, limit: Int = 4 * 1024 * 1024) throws -> Data {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix(directory.path + "/"), url.resolvingSymlinksInPath().path == path else {
            throw DesktopError.invalidArtifact
        }
        do { return try BoundedFile.read(url, limit: limit) }
        catch { throw DesktopError.invalidArtifact }
    }

    func checkArtifact(_ image: BuildStatus.Image) throws -> Data {
        guard image.isPrepared, let path = image.image, let digest = image.sha256 else { throw DesktopError.invalidArtifact }
        let bytes = try readArtifact(URL(fileURLWithPath: path))
        guard BoundedFile.hexDigest(bytes) == digest else { throw DesktopError.invalidArtifact }
        return bytes
    }
}

/// Validated firmware, copied out under names that say what is inside.
public struct TransferArtifacts: Sendable {
    public let urls: [URL]
    public let sha256: String
    public let bwmVersion: String?

    /// Copies the exact bytes that passed validation into a private temporary folder.
    static func stage(in checkout: UpdaterCheckout, status: BuildStatus, includeBWM: Bool) throws -> Self {
        let exported = try checkout.readArtifact(checkout.wirelessExport)
        guard status.wirelessEligible, let digest = status.pm5.sha256, let osLine = status.pm5.osLine,
              validWirelessExport(exported, expectedSHA256: digest) else {
            throw DesktopError.invalidArtifact
        }
        var files = [("PM5-OS-\(osLine.firmwareVersion).elf", exported)]
        var bwmVersion: String?
        if includeBWM {
            guard let version = status.bwm.imageVersion, !version.isEmpty else {
                throw DesktopError.invalidArtifact
            }
            let bytes = try checkout.checkArtifact(status.bwm)
            guard bytes.count >= 288, bytes[0] == 0xE9, (1...16).contains(bytes[1]),
                  bytes[12...13].elementsEqual([0x0C, 0x00]), bytes[32...35].elementsEqual([0x32, 0x54, 0xCD, 0xAB]),
                  String(bytes: bytes[48..<80].prefix { $0 != 0 }, encoding: .utf8) == version else {
                throw DesktopError.invalidArtifact
            }
            files.append(("PM5-Module-\(version).bin", bytes))
            bwmVersion = version
        }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("PM5-Export-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let urls = try files.map { name, bytes in
            // Versions come from the updater's records; keep only characters that are safe in a file name.
            let safe = String(name.replacingOccurrences(of: " · ", with: "-").map { $0.isASCII && ($0.isLetter || $0.isNumber || "-._".contains($0)) ? $0 : "-" })
            let url = folder.appendingPathComponent(safe)
            try bytes.write(to: url, options: .withoutOverwriting)
            return url
        }
        return Self(urls: urls, sha256: digest, bwmVersion: bwmVersion)
    }

    static func validWirelessExport(_ data: Data, expectedSHA256: String) -> Bool {
        let marker = Data("PM5-BWM-OS-v1\0".utf8)
        let trailerLength = marker.count + SHA256.Digest.byteCount
        guard data.count > trailerLength, data.starts(with: [0x7F, 0x45, 0x4C, 0x46, 1, 1]),
              data.suffix(trailerLength).starts(with: marker) else { return false }
        let digest = SHA256.hash(data: data.dropLast(trailerLength))
        return data.suffix(SHA256.Digest.byteCount).elementsEqual(digest)
            && digest.map { String(format: "%02x", $0) }.joined() == expectedSHA256
    }
}
