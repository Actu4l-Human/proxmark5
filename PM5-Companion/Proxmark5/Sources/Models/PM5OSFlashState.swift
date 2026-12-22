import Foundation
import Observation

@MainActor @Observable final class PM5OSFlashState {
    var image: PM5OSImage?
    var filename = ""
    var imageSHA256: String?
    var expectedSHA256 = ""

    /// No pasted digest is optional. A nonempty paste must match the entire digest.
    var digestMatches: Bool? {
        let pasted = expectedSHA256.filter { !$0.isWhitespace }.lowercased()
        guard !pasted.isEmpty else { return nil }
        guard pasted.count == 64, pasted.allSatisfy(\.isHexDigit), let actual = imageSHA256 else { return false }
        return pasted == actual.lowercased()
    }

    var isImporting = false
    var isRunning = false
    var phase: PM5OSFlasher.Phase?
    var sectorsWritten = 0
    var sectorCount = 0
    var record: PM5RecoveryJournal.OSFlashEntry?
    static let prompt = "Choose the PM5 OS file from PM5 Desktop or ./update.py export-os."
    var message = prompt

    var isInterrupted: Bool { record?.phase == .entering || record?.phase == .writing }

    func report(_ phase: PM5OSFlasher.Phase, done: Int, total: Int) {
        self.phase = phase
        sectorsWritten = done
        sectorCount = total
        switch phase {
        case .enteringBootloader: message = "Connecting to the PM5 bootloader…"
        case .identifying: message = "Checking the bootloader and chip…"
        case .writing: message = "Writing sector \(done) of \(total)…"
        case .verifying: message = "Verifying the written OS…"
        case .restarting: message = "Restarting the PM5…"
        }
    }

    func restore(_ entry: PM5RecoveryJournal.OSFlashEntry?) {
        record = entry
        guard let entry else { message = Self.prompt; return }
        switch entry.phase {
        case .entering:
            message = "An OS update of \(entry.device.description) was started but never reached the write step; "
                + "the PM5 OS was not changed. If the PM5 no longer answers, power-cycle it."
        case .writing:
            message = "An OS update of \(entry.device.description) with \(entry.filename) was interrupted while writing, "
                + "so the OS may be incomplete. Keep the PM5 powered. If its OS responds, connect normally to check it. "
                + "If still in bootloader mode, choose the PM5 OS file from PM5 Desktop or ./update.py export-os and tap Retry. "
                + "If it already lost power and no longer starts, "
                + "hold its button about 4 seconds while plugging in the USB port next to the button and run "
                + "./update.py flash-pm5 on a Mac."
        case .verified:
            message = "The bootloader verified \(entry.filename) (\(entry.imageLabel)). Reconnect to confirm the PM5 started it. "
                + "If the PM5 is still in bootloader mode, restart it manually. "
                + "FPGA and BWM firmware are not updated by this app."
        }
    }
}
