import Foundation
import Observation

@MainActor @Observable final class PM5TuningState {
    struct Reading: Identifiable, Equatable {
        let id: Int
        let elapsedSeconds: Double
        let millivolts: UInt32
    }

    enum RGBState: Equatable {
        case unknown, released, override(PM5AntennaRGB)
    }

    var sweep: PM5AntennaSweep?
    var isSweeping = false
    private(set) var sweepBaseline: PM5AntennaSweep?
    private(set) var liveMode: PM5AntennaTuning.Mode?
    private(set) var liveSamples: [Reading] = []
    private(set) var isRunning = false
    private(set) var stopRequested = false
    var liveMessage: String?
    var rgbState: RGBState = .unknown
    private var liveBaselines: [PM5AntennaTuning.Mode: UInt32] = [:]

    func beginLive(_ mode: PM5AntennaTuning.Mode) {
        liveMode = mode
        liveSamples.removeAll(keepingCapacity: true)
        isRunning = true
        stopRequested = false
        liveMessage = nil
    }

    func recordLive(_ millivolts: UInt32, elapsed: Duration) {
        let parts = elapsed.components
        let seconds = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        liveSamples.append(Reading(id: liveSamples.count, elapsedSeconds: seconds, millivolts: millivolts))
    }

    func requestStop() {
        if isRunning { stopRequested = true }
    }

    func finishLive() {
        isRunning = false
        stopRequested = false
    }

    var liveBaselineSnapshot: [PM5AntennaTuning.Mode: UInt32] { liveBaselines }

    func restore(sweep: PM5AntennaSweep?, live: [PM5AntennaTuning.Mode: UInt32]) {
        sweepBaseline = sweep
        liveBaselines = live
    }

    func captureSweepBaseline() { sweepBaseline = sweep }
    func clearSweepBaseline() { sweepBaseline = nil }

    func liveBaseline(for mode: PM5AntennaTuning.Mode) -> UInt32? { liveBaselines[mode] }

    func captureLiveBaseline(for mode: PM5AntennaTuning.Mode) {
        guard liveMode == mode, let latest = liveSamples.last else { return }
        liveBaselines[mode] = latest.millivolts
    }

    func clearLiveBaseline(for mode: PM5AntennaTuning.Mode) { liveBaselines[mode] = nil }

    func reset() {
        finishLive()
        liveMessage = nil
        isSweeping = false
        sweep = nil
        sweepBaseline = nil
        liveMode = nil
        liveSamples.removeAll()
        liveBaselines.removeAll()
        rgbState = .unknown
    }
}
