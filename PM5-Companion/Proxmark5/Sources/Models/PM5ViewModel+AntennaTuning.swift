import Foundation

extension PM5ViewModel {
    var antennaSweepBlocker: String? { antennaTuningBlocker(for: PM5AntennaSweep.command, requiresRF: true) }
    var antennaRGBBlocker: String? { antennaTuningBlocker(for: PM5AntennaRGB.command, requiresRF: false) }

    func liveTuningBlocker(for mode: PM5AntennaTuning.Mode) -> String? {
        antennaTuningBlocker(for: mode.command, requiresRF: true)
    }

    private func antennaTuningBlocker(for command: UInt16, requiresRF: Bool) -> String? {
        guard isConnected && isResponsive && capabilities != nil else { return "Connect and validate a PM5 first." }
        if let revalidationBlocker { return revalidationBlocker }
        guard PM5Capabilities.reportsAntennaTuningOS(version ?? "") else {
            return "This PM5 OS is not reviewed for antenna tools."
        }
        guard capabilities?.supports(command) == true else {
            return "The PM5 does not report support for this antenna tool."
        }
        if requiresRF && !canUseRF { return "Finish session validation and RF recovery before starting." }
        if !isRecoveryReady || recoveryError != nil || requiresRecoveryValidation || isLifecycleTransitioning {
            return "Finish session validation before sending device commands."
        }
        if isBusy || radioMode != .none { return "Wait for the current PM5 operation to finish." }
        return nil
    }

    func captureSweepBaseline() {
        tuning.captureSweepBaseline()
        persistTuningBaselines()
    }

    func clearSweepBaseline() {
        tuning.clearSweepBaseline()
        persistTuningBaselines()
    }

    func captureLiveBaseline(for mode: PM5AntennaTuning.Mode) {
        tuning.captureLiveBaseline(for: mode)
        persistTuningBaselines()
    }

    func clearLiveBaseline(for mode: PM5AntennaTuning.Mode) {
        tuning.clearLiveBaseline(for: mode)
        persistTuningBaselines()
    }

    private func persistTuningBaselines() {
        guard let device = connectedDeviceContext else { return }
        let store = PM5TuningBaselineStore(location: vault.tuningLocation)
        do {
            var records = try store.load().filter { $0.device != device }
            let live = tuning.liveBaselineSnapshot
            if tuning.sweepBaseline != nil || !live.isEmpty {
                records.append(PM5TuningBaseline(device: device, sweep: tuning.sweepBaseline, live: live, savedAt: Date()))
            }
            records.sort { $0.savedAt > $1.savedAt }
            try store.save(Array(records.prefix(PM5TuningBaselineStore.maximumRecords)))
        } catch { log("Antenna baselines could not be saved: \(error.localizedDescription)") }
    }

    func restoreTuningBaselines() {
        tuning.restore(sweep: nil, live: [:])
        guard let device = connectedDeviceContext else { return }
        do {
            let store = PM5TuningBaselineStore(location: vault.tuningLocation)
            if let saved = try store.load().first(where: { $0.device == device }) {
                tuning.restore(sweep: saved.sweep, live: saved.live)
            }
        } catch { log("Antenna baselines could not be loaded: \(error.localizedDescription)") }
    }

    func measureAntennaSweep() {
        if let blocker = antennaSweepBlocker { errorText = blocker; return }
        let epoch = connectionEpoch
        let accepted = run("Measuring antennas", requireRF: true, dropField: true, onFinish: {
            if self.connectionEpoch == epoch { self.tuning.isSweeping = false }
        }, {
            let reply = try await self.request(PM5AntennaSweep.command, label: "Antenna sweep", timeout: 12)
            self.tuning.sweep = try PM5AntennaSweep(reply: reply)
        })
        if accepted { tuning.isSweeping = true }
    }

    func startLiveTuning(_ mode: PM5AntennaTuning.Mode) {
        if let blocker = liveTuningBlocker(for: mode) { errorText = blocker; return }
        let epoch = connectionEpoch
        let accepted = run("Live antenna tuning", requireRF: true, dropField: true, onFinish: {
            if self.connectionEpoch == epoch && self.tuning.isRunning { self.tuning.finishLive() }
        }, {
            guard !self.tuning.stopRequested else { return }
            try await self.runLiveTuning(mode, epoch: epoch)
        })
        if accepted { tuning.beginLive(mode) }
    }

    func stopTuning() { tuning.requestStop() }

    private func runLiveTuning(_ mode: PM5AntennaTuning.Mode, epoch: UInt64) async throws {
        let message: String
        do {
            message = try await readLiveTuning(mode)
        } catch let readingError {
            // START may already have energized the field even when its reply was invalid.
            if connectionEpoch == epoch { tuning.requestStop() }
            try await turnTuningOff(mode, epoch: epoch)
            throw readingError
        }
        if connectionEpoch == epoch { tuning.requestStop() }
        try await turnTuningOff(mode, epoch: epoch)
        if connectionEpoch == epoch && isConnected { tuning.liveMessage = message }
    }

    private func readLiveTuning(_ mode: PM5AntennaTuning.Mode) async throws -> String {
        let startedAt = ContinuousClock.now
        let deadline = startedAt.advanced(by: .seconds(20))
        let start = try await request(mode.command, payload: mode.payload(for: .start),
                                      label: "Start tuning", timeout: 2)
        try ensureSuccess(start, context: "Start tuning")
        try mode.checkAcknowledgement(start)
        while true {
            try Task.checkCancellation()
            if tuning.stopRequested { return "Live tuning stopped." }
            guard ContinuousClock.now < deadline else { break }
            let reply = try await request(mode.command, payload: mode.payload(for: .sample),
                                          label: "Read antenna voltage", timeout: 1.5)
            if reply.status == PM5AntennaTuning.buttonAbortStatus { return "Stopped by the PM5 button." }
            try ensureSuccess(reply, context: "Read antenna voltage")
            let millivolts = try mode.millivolts(reply)
            if tuning.stopRequested { return "Live tuning stopped." }
            let now = ContinuousClock.now
            tuning.recordLive(millivolts, elapsed: startedAt.duration(to: now))
            if now < deadline { try await Task.sleep(until: min(deadline, now.advanced(by: .milliseconds(250)))) }
        }
        return "20-second live tuning limit reached."
    }

    private func turnTuningOff(_ mode: PM5AntennaTuning.Mode, epoch: UInt64) async throws {
        guard connectionEpoch == epoch, isConnected, !Task.isCancelled else { return }
        do {
            let off = try await request(mode.command, payload: mode.payload(for: .off), label: "Stop tuning",
                                        timeout: 1.5, allowDuringShutdown: true,
                                        matches: { $0.payload.count != 4 })
            // A delayed paired button-abort sample is four bytes, never an OFF acknowledgement.
            try mode.checkAcknowledgement(off)
        } catch let offError {
            guard connectionEpoch == epoch, isConnected, !Task.isCancelled else { throw offError }
            do {
                // This command writes FPGA_MAJOR_MODE_OFF for LF as well as HF. A fresh pong
                // proves the control frame reached the firmware before another operation starts.
                try await sendControl(PM5Command.hfDropField)
                guard connectionEpoch == epoch, isConnected else { throw PM5CommandSession.SessionError.disconnected }
                let pong = try await request(PM5Wire.Command.ping, label: "Confirm field-off", timeout: 1.5,
                                             allowDuringShutdown: true)
                try ensureSuccess(pong, context: "Confirm field-off")
            } catch {
                if connectionEpoch == epoch && isConnected { invalidateCommandStream() }
                throw error
            }
            throw PM5FeatureError.invalidResponse("Tuning OFF was not acknowledged. The PM5 confirmed field-off instead.")
        }
    }

    func setAntennaRGB(_ color: PM5AntennaRGB) {
        if let blocker = antennaRGBBlocker { errorText = blocker; return }
        run(color == .release ? "Releasing antenna LED" : "Setting antenna LED") {
            self.tuning.rgbState = .unknown
            let reply = try await self.request(PM5AntennaRGB.command, payload: color.payload,
                                              label: "Set antenna LED", timeout: 3)
            try self.ensureSuccess(reply, context: "Antenna LED")
            try PM5AntennaRGB.checkAcknowledgement(reply)
            self.tuning.rgbState = color == .release ? .released : .override(color)
        }
    }
}
