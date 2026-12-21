import Foundation

struct PM5UpdateReceipt: Codable, Identifiable {
    enum Component: String, Codable, Equatable {
        case pm5OS = "PM5 OS"
        case bwm = "BWM"
    }

    enum Outcome: String, Codable, Equatable {
        case interrupted = "Interrupted"
        case finalizationUnconfirmed = "Finalization unconfirmed"
        case acknowledged = "Acknowledged"
        case checksumVerified = "Written and checksum verified"
        case versionMatches = "Reported version matches"
        case versionDiffers = "Reported version differs"
        case failedBeforeWriting = "Failed before writing"

        var isVersionCheck: Bool { self == .versionMatches || self == .versionDiffers }
    }

    let id: UUID
    let date: Date
    let component: Component
    let version: String?
    let result: Outcome
    var outcome: String { result.rawValue }

    static func safeVersion(_ version: String, for component: Component, device: PM5DeviceContext) -> String? {
        guard !device.endpoint.isEmpty, !version.localizedCaseInsensitiveContains(device.endpoint),
              isFirmwareLabel(version, for: component) else { return nil }
        return version
    }

    static func isFirmwareLabel(_ version: String, for component: Component) -> Bool {
        let ipv4 = #"(?:[0-9]{1,3}\.){3}[0-9]{1,3}"#
        let uuid = #"[0-9a-fA-F]{8}-(?:[0-9a-fA-F]{4}-){3}[0-9a-fA-F]{12}"#
        guard !version.isEmpty, version.utf8.count <= 96,
              version.range(of: "\(ipv4)|\(uuid)", options: .regularExpression) == nil else {
            return false
        }
        let expression = switch component {
        case .pm5OS: #"\A[A-Za-z0-9][A-Za-z0-9._+/\-]*\z"#
        case .bwm: #"\A[A-Za-z0-9][A-Za-z0-9._+\-]*\z"#
        }
        return version.range(of: expression, options: .regularExpression) != nil
    }
}
