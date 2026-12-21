import Foundation

/// A presentation of the existing session owner; this never starts or stops work.
struct PM5SessionStatus: Equatable {
    enum Tone { case neutral, ready, working, warning }
    enum StopState { case hidden, available, stopping }

    let connection: String
    let battery: String?
    let batteryLow: Bool
    let title: String
    let detail: String
    let tone: Tone
    let stop: StopState
    let warning: String?
    let needsDeviceAttention: Bool
}

@MainActor
extension PM5ViewModel {
    var sessionStatus: PM5SessionStatus {
        let connection = "\(transport.rawValue) · " + (isConnected ? "Connected" :
            isConnecting ? "Connecting" : isSearching ? "Searching" : "Disconnected")
        let warning = rfShutdownUnconfirmed ? "RF shutdown unconfirmed" : nil
        func status(_ title: String, _ detail: String, _ tone: PM5SessionStatus.Tone,
                    stop: PM5SessionStatus.StopState = .hidden, attention: Bool = false) -> PM5SessionStatus {
            var charge: String?
            var low = false
            if let battery, battery.isPresent, battery.gaugeOK {
                let charging = battery.chargingState == 1 || battery.chargingState == 2
                charge = "\(battery.chargePercent)%" + (charging ? " charging" : "")
                low = battery.chargePercent < 15 && battery.chargingState == 0
            }
            return PM5SessionStatus(connection: connection, battery: charge, batteryLow: low,
                                    title: title, detail: detail, tone: tone, stop: stop,
                                    warning: warning, needsDeviceAttention: attention || warning != nil)
        }

        // An outstanding marker for another endpoint must never hide this session's STOP.
        if isLifecycleTransitioning {
            return status("Closing session", "Waiting for PM5 cleanup…", .working,
                          stop: radioMode == .none ? .hidden : .stopping)
        }
        switch radioMode {
        case .lfWatch, .hfSniff, .hfEmulation:
            return status(radioMode.rawValue, isStartingRF ? "Starting RF command…" : "",
                          .working, stop: .available)
        case .stopping:
            // A failed Stop stays in .stopping but must be offered again.
            return status("Stopping RF activity",
                          stopFailed ? "Stop failed — press Stop again or disconnect PM5." : "Waiting for PM5…",
                          .working, stop: stopFailed ? .available : .stopping, attention: true)
        case .none: break
        }

        // Keep the current operation visible even when another endpoint needs recovery.
        if osFlash.isRunning {
            return status("Updating PM5 OS", "Keep the PM5 powered and nearby; keep this app open.", .working)
        }
        if firmwareUpdate.isUpdating {
            return status("Updating BWM firmware", "Keep PM5 connected. RF commands are unavailable.", .working)
        }
        if tuning.isRunning || inventory.isRunning || isIdentifying {
            let title = tuning.isRunning ? "Live antenna tuning" : (inventory.isRunning ? "Field inventory" : "Looking for a tag")
            let stopping = tuning.stopRequested || inventory.stopRequested || (isIdentifying && identifyStopRequested)
            return status(title, stopping ? "Finishing the current request…" : "Stop finishes the current request first.",
                          .working, stop: stopping ? .stopping : .available)
        }
        if isBusy {
            return status(isResponsive && capabilities != nil ? "Device busy" : "Validating PM5",
                          progress, .working)
        }

        if recoveryError != nil {
            return status("Recovery needed", "RF is blocked. Open Device to recover the journal.", .warning, attention: true)
        }
        if !isRecoveryReady {
            return status("Loading recovery state", "Wait before starting RF commands.", .working)
        }
        if requiresRecoveryValidation {
            return status("Validation required", "Reconnect from Device before starting RF commands.", .warning, attention: true)
        }
        if rfShutdownUnconfirmed {
            return status("RF shutdown unconfirmed", "Stop or power off the PM5.",
                          .warning, attention: true)
        }
        if let revalidationBlocker {
            return status("Reconnect required", revalidationBlocker, .warning, attention: true)
        }
        if isReconnectPending {
            return status("Reconnecting soon", "Cancel in Device to stay disconnected.", .working, attention: true)
        }
        if isConnecting {
            return status("Connecting to PM5", "RF will be available after validation.", .working, attention: true)
        }
        if !isConnected {
            return status(isSearching ? "Searching for PM5" : "Connect to use RF",
                          "Choose a connection in Device.", .neutral, attention: true)
        }
        if isVaultBusy {
            return status("Saving local data", "RF commands will be available when storage finishes.", .working)
        }
        guard canUseRF else {
            return status("RF unavailable", compatibilityMessage, .warning, attention: true)
        }
        return status("Ready for RF", "No active RF command", .ready)
    }
}
