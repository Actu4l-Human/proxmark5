import Foundation
import Observation

/// Observed connection context, not an authenticated hardware identifier.
/// A different endpoint must never inherit another endpoint's OTA verification.
struct PM5DeviceContext: Sendable, Equatable, Codable {
    let transport: String
    let endpoint: String
    var description: String { "\(transport) · \(endpoint)" }
}

struct PM5FirmwareUploadRecord: Sendable, Equatable, Codable {
    let id: UUID
    let filename: String
    let imageVersion: String
    let imageSHA256: String
    let device: PM5DeviceContext
    let startedAt: Date
}

struct PM5ImportedFirmware: Sendable {
    let image: PM5BWMFirmware.Image
    let sha256: String
}

@MainActor
@Observable
final class PM5FirmwareUpdateState {
    enum VerificationStatus: String, Equatable, Sendable, Codable {
        case none, awaitingVersion, reportedVersionMatches, versionMismatch, differentDevice, versionUnavailable, uploadInterrupted
    }

    var image: PM5BWMFirmware.Image?
    var filename = ""
    var selectedImageSHA256: String?
    var runningVersion: String?
    var bytesSent = 0
    var isUpdating = false
    var isImporting = false
    var verificationRecord: PM5FirmwareUploadRecord?
    var uploadPhase: PM5RecoveryJournal.Phase?
    var verificationStatus: VerificationStatus = .none
    /// Only an acknowledged END plus a matching reported version resolves an
    /// attempt. A version match while END's outcome is unknown (`.uploading`
    /// or `.finalizing`) cannot imply the device accepted the final write.
    var awaitingVerification: Bool {
        verificationRecord != nil && (uploadPhase != .acknowledged || verificationStatus != .reportedVersionMatches)
    }
    static let selectImagePrompt = "Select a BWM ESP32-C2 application image from Files."
    var message = selectImagePrompt

    var verificationHeading: String {
        if uploadPhase == .uploading || uploadPhase == .finalizing {
            return verificationStatus == .reportedVersionMatches
                ? "Upload interrupted · reported version matches" : "Upload interrupted"
        }
        return verificationStatus == .reportedVersionMatches ? "Previous upload · reported version matched" : "Verification pending"
    }

    /// One projection for persisted and live disconnect paths: an upload that
    /// never reached finalization restores as interrupted unless a version
    /// observation was already recorded.
    static func displayStatus(phase: PM5RecoveryJournal.Phase?, status: VerificationStatus) -> VerificationStatus {
        phase == .uploading && [.none, .awaitingVersion].contains(status) ? .uploadInterrupted : status
    }

    static func unknownFinalizationGuidance(at endpoint: String) -> String {
        "The old BWM version may still be running until restart. Manually restart the PM5, reconnect to \(endpoint), and read the running BWM version before retrying."
    }

    func restoreVerification(_ entry: PM5RecoveryJournal.OTAEntry?) {
        verificationRecord = entry?.record
        uploadPhase = entry?.phase
        runningVersion = nil
        guard let entry else {
            verificationStatus = .none
            message = Self.selectImagePrompt
            return
        }
        verificationStatus = Self.displayStatus(phase: entry.phase, status: entry.status)
        let record = entry.record
        switch verificationStatus {
        case .reportedVersionMatches:
            message = "A previous version check matched recorded image \(record.filename) (\(record.imageVersion)) at \(record.device.description). This compares reported versions; it does not verify installed image bytes."
        case .versionMismatch:
            message = "A previous version check at \(record.device.description) did not match recorded image \(record.filename) (\(record.imageVersion)). Verification remains pending."
        case .differentDevice:
            message = "A previous version check came from a different or unknown device endpoint. Recorded image \(record.filename) remains tied to \(record.device.description)."
        case .versionUnavailable:
            message = "A previous version check could not compare a version for recorded image \(record.filename). Verification remains pending."
        case .uploadInterrupted:
            message = "Upload of \(record.filename) was interrupted before finalization was recorded. No version comparison has been recorded."
        case .none, .awaitingVersion:
            message = "Recorded image \(record.filename) awaits a reported version check at \(record.device.description)."
        }
        appendInterruptedUploadExplanation()
    }

    private func appendInterruptedUploadExplanation() {
        if uploadPhase == .uploading || uploadPhase == .finalizing {
            message += " The interrupted attempt remains unresolved: END acknowledgement was not recorded."
        }
        if uploadPhase == .finalizing, let record = verificationRecord {
            message += " " + Self.unknownFinalizationGuidance(at: record.device.description)
        }
    }

    func evaluateRunningVersion(_ value: String, device: PM5DeviceContext?) {
        runningVersion = value
        guard let record = verificationRecord else { return }
        // Preserve the interrupted phase when callers still use the legacy status-only setup.
        if uploadPhase == nil && verificationStatus == .uploadInterrupted { uploadPhase = .uploading }
        defer { appendInterruptedUploadExplanation() }
        guard device == record.device else {
            verificationStatus = .differentDevice
            message = "Version \(value) came from a different or unknown device endpoint. Pending upload \(record.filename) remains tied to \(record.device.description)."
            return
        }
        guard !record.imageVersion.isEmpty else {
            verificationStatus = .versionUnavailable
            message = "Uploaded \(record.filename) has no image version to compare. \(record.device.description) reports \(value); verification remains pending."
            return
        }
        if value == record.imageVersion {
            verificationStatus = .reportedVersionMatches
            message = "\(record.device.description) reported \(value), matching recorded image \(record.filename). This compares reported versions; it does not verify installed image bytes."
        } else {
            verificationStatus = .versionMismatch
            message = "\(record.device.description) reports \(value), but recorded image \(record.filename) expects \(record.imageVersion). Verification remains pending."
        }
    }
}
