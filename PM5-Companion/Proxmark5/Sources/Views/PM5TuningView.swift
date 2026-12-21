import AVFAudio
import Charts
import SwiftUI

/// Embedded in Device tools; the parent owns navigation and the session-wide Stop.
@MainActor
struct PM5TuningView: View {
    @ObservedObject var model: PM5ViewModel

    var body: some View {
        PM5SweepCard(model: model)
        PM5LiveTuningCard(model: model)
        PM5AntennaRGBCard(model: model)
    }
}

@MainActor
private struct PM5SweepCard: View {
    @ObservedObject var model: PM5ViewModel
    private var state: PM5TuningState { model.tuning }
    @State private var selectedFrequency: Double?

    var body: some View {
        PM5Card(title: "Antenna sweep") {
            Text("The graph measures the 125 kHz tank. The LF and HF spot readings below are separate measurements.")
                .font(.caption).foregroundStyle(.secondary)
            Button("Measure antenna sweep", systemImage: "waveform.path") { model.measureAntennaSweep() }
                .buttonStyle(.borderedProminent)
                .disabled(model.antennaSweepBlocker != nil)
                .accessibilityIdentifier("tuning.sweep")
            if state.isSweeping {
                ProgressView("Measuring both bands (about 5 seconds)…")
                Text("The PM5 finishes the sweep and turns its field off automatically.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let blocker = model.antennaSweepBlocker {
                Text(blocker).font(.caption).foregroundStyle(.secondary)
            }
            if let sweep = state.sweep {
                graph(sweep, baseline: state.sweepBaseline)
                if let peak = sweep.peak {
                    LabeledContent("LF sweep peak") {
                        Text("\(frequency(peak.frequencyKHz)) · \(voltage(peak.millivolts))")
                    }
                } else {
                    LabeledContent("LF sweep peak", value: "No measurable peak")
                }
                measurement("LF 125 kHz", sweep.lf125Millivolts, comparedWith: state.sweepBaseline?.lf125Millivolts)
                measurement("LF 134 kHz", sweep.lf134Millivolts, comparedWith: state.sweepBaseline?.lf134Millivolts)
                measurement("HF 13.56 MHz", sweep.hfMillivolts, comparedWith: state.sweepBaseline?.hfMillivolts)
                let configured = PM5AntennaSweep.frequencyKHz(divisor: sweep.configuredDivisor)
                LabeledContent("Configured LF · \(frequency(configured))", value: voltage(sweep.configuredMillivolts))
                VStack(alignment: .leading, spacing: 8) {
                    Button(state.sweepBaseline == nil ? "Save sweep baseline" : "Replace sweep baseline") {
                        state.captureSweepBaseline()
                    }
                    .accessibilityIdentifier("tuning.baseline")
                    if state.sweepBaseline != nil {
                        Button("Clear sweep baseline") { state.clearSweepBaseline() }
                    }
                }
                .buttonStyle(.bordered)
                .disabled(state.isSweeping)
                Text("Baseline and readings stay on this connection only.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func measurement(_ label: String, _ current: UInt32, comparedWith baseline: UInt32?) -> some View {
        LabeledContent(label) {
            Text(voltage(current))
            if let baseline {
                Text("\(voltageDelta(current, baseline)) vs. baseline").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func graph(_ sweep: PM5AntennaSweep, baseline: PM5AntennaSweep?) -> some View {
        let selected = selectedFrequency.flatMap { frequency in
            sweep.samples.min { abs($0.frequencyKHz - frequency) < abs($1.frequencyKHz - frequency) }
        }
        return VStack(alignment: .leading, spacing: 4) {
            Chart {
                if let baseline {
                    ForEach(baseline.samples) { sample in
                        LineMark(x: .value("Frequency", sample.frequencyKHz),
                                 y: .value("Voltage", Int(sample.millivolts)), series: .value("Sweep", "Baseline"))
                            .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3])).foregroundStyle(Color.secondary)
                    }
                }
                ForEach(sweep.samples) { sample in
                    LineMark(x: .value("Frequency", sample.frequencyKHz),
                             y: .value("Voltage", Int(sample.millivolts)), series: .value("Sweep", "Current"))
                        .foregroundStyle(Color.accentColor)
                }
                if let peak = sweep.peak {
                    PointMark(x: .value("Peak frequency", peak.frequencyKHz),
                              y: .value("Peak voltage", Int(peak.millivolts)))
                        .foregroundStyle(Color.accentColor)
                }
                if let selected {
                    RuleMark(x: .value("Selected frequency", selected.frequencyKHz))
                        .foregroundStyle(Color.secondary)
                }
            }
            .chartXSelection(value: $selectedFrequency)
            .chartXAxisLabel("Frequency (kHz)").chartYAxisLabel("Voltage (mV)")
            .frame(height: 180)
            .accessibilityLabel("125 kilohertz tank sweep")
            .accessibilityIdentifier("tuning.sweep.chart")
            if let selected {
                Text("\(frequency(selected.frequencyKHz)) · approx. \(voltage(selected.millivolts))")
                    .font(.caption.monospacedDigit())
            } else {
                Text("Drag across the curve to inspect a sample.").font(.caption).foregroundStyle(.secondary)
            }
            if baseline != nil {
                Text("Solid line: latest sweep. Dashed line: baseline.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

@MainActor
private struct PM5LiveTuningCard: View {
    @ObservedObject var model: PM5ViewModel
    @State private var mode: PM5AntennaTuning.Mode = .hf
    @State private var audible = false
    @State private var nextAnnouncement: Double = 0
    @State private var speech = AVSpeechSynthesizer()
    private var state: PM5TuningState { model.tuning }
    private var latest: PM5TuningState.Reading? { state.liveMode == mode ? state.liveSamples.last : nil }
    private var baseline: UInt32? { state.liveBaseline(for: mode) }

    var body: some View {
        PM5Card(title: "Live tuning") {
            Text("Tune one band at a time. The app begins shutdown after 20 seconds or when you tap Stop.")
                .font(.caption).foregroundStyle(.secondary)
            Label {
                Text("Losing the connection can leave the field on. "
                     + "If tuning is interrupted, use the PM5’s physical stop or power controls immediately.")
            } icon: {
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            }
            .font(.caption)
            Picker("Antenna band", selection: $mode) {
                ForEach(PM5AntennaTuning.Mode.allCases, id: \.self) { band in
                    Text(band.displayName).tag(band)
                }
            }
            .disabled(state.isRunning)
            .accessibilityIdentifier("tuning.live.mode")
            Toggle("Speak voltage while tuning", isOn: $audible)
                .accessibilityHint("Announces live readings at intervals so you can tune without looking at the screen")
            if state.isRunning {
                Button(role: .destructive) { model.stopTuning() } label: {
                    Label(state.stopRequested ? "Stopping…" : "Stop live tuning", systemImage: "stop.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(state.stopRequested)
                .accessibilityIdentifier("tuning.live.stop")
            } else {
                Button("Start live tuning", systemImage: "waveform", action: { model.startLiveTuning(mode) })
                    .buttonStyle(.borderedProminent)
                    .disabled(model.liveTuningBlocker(for: mode) != nil)
                    .accessibilityIdentifier("tuning.live.start")
                if let blocker = model.liveTuningBlocker(for: mode) {
                    Text(blocker).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let latest {
                LabeledContent("Latest voltage", value: voltage(latest.millivolts))
                    .monospacedDigit().accessibilityIdentifier("tuning.live.voltage")
                liveGraph(latest)
                if let baseline {
                    LabeledContent("Baseline", value: voltage(baseline))
                    LabeledContent("Change from baseline", value: voltageDelta(latest.millivolts, baseline))
                }
                VStack(alignment: .leading, spacing: 8) {
                    Button(baseline == nil ? "Save live baseline" : "Replace live baseline") {
                        state.captureLiveBaseline(for: mode)
                    }
                    .accessibilityIdentifier("tuning.live.baseline")
                    if baseline != nil {
                        Button("Clear live baseline") { state.clearLiveBaseline(for: mode) }
                    }
                }
                .buttonStyle(.bordered)
            } else if state.isRunning && !state.stopRequested {
                ProgressView("Waiting for the first reading…")
            } else if let baseline {
                LabeledContent("Baseline", value: voltage(baseline))
                Button("Clear live baseline") { state.clearLiveBaseline(for: mode) }
            }
            if state.liveMode == mode, let message = state.liveMessage {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .onChange(of: latest) { _, reading in
            guard let reading, audible, state.isRunning, !state.stopRequested,
                  reading.elapsedSeconds >= nextAnnouncement, !speech.isSpeaking else { return }
            nextAnnouncement = reading.elapsedSeconds + 2.5
            let volts = (Double(reading.millivolts) / 1000).formatted(.number.precision(.fractionLength(2)))
            let utterance = AVSpeechUtterance(string: "\(volts) volts")
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate
            speech.speak(utterance)
        }
        .onChange(of: audible) { _, enabled in
            if enabled { speech.usesApplicationAudioSession = false } else { speech.stopSpeaking(at: .immediate) }
        }
        .onChange(of: state.stopRequested) { _, stopping in
            if stopping { speech.stopSpeaking(at: .immediate) }
        }
        .onChange(of: state.isRunning) { _, running in
            if running { nextAnnouncement = 0 } else { speech.stopSpeaking(at: .immediate) }
        }
        .onDisappear {
            speech.stopSpeaking(at: .immediate)
            model.stopTuning()
        }
    }

    private func liveGraph(_ latest: PM5TuningState.Reading) -> some View {
        Chart {
            if let baseline {
                RuleMark(y: .value("Baseline voltage", Int(baseline)))
                    .lineStyle(StrokeStyle(lineWidth: 2, dash: [4, 3])).foregroundStyle(Color.secondary)
            }
            ForEach(state.liveSamples) { sample in
                LineMark(x: .value("Elapsed seconds", sample.elapsedSeconds),
                         y: .value("Voltage", Int(sample.millivolts)))
                    .foregroundStyle(Color.accentColor)
            }
            PointMark(x: .value("Elapsed seconds", latest.elapsedSeconds),
                      y: .value("Latest voltage", Int(latest.millivolts)))
                .foregroundStyle(Color.accentColor)
        }
        .chartXAxisLabel("Elapsed (s)").chartYAxisLabel("Voltage (mV)")
        .frame(height: 140)
        .accessibilityLabel("Live voltage trend for \(mode.displayName)")
    }
}

@MainActor
private struct PM5AntennaRGBCard: View {
    @ObservedObject var model: PM5ViewModel
    @State private var red = 0.0
    @State private var green = 80.0
    @State private var blue = 0.0

    private var color: PM5AntennaRGB {
        PM5AntennaRGB(red: UInt8(red), green: UInt8(green), blue: UInt8(blue))
    }

    var body: some View {
        PM5Card(title: "Antenna LED") {
            Text("Applying a color overrides the PM5 power indicator until you release it or restart the PM5. "
                 + "Disconnecting does not release it.")
                .font(.caption).foregroundStyle(.secondary)
            switch model.tuning.rgbState {
            case .unknown: Text("No LED command confirmed on this connection.")
            case .released: Text("Power indicator release acknowledged.")
            case .override(let value): Text("Color acknowledged: R \(value.red), G \(value.green), B \(value.blue).")
            }
            Menu("Color presets", systemImage: "paintpalette") {
                Button("Red") { choose(160, 0, 0) }
                Button("Green") { choose(0, 80, 0) }
                Button("Blue") { choose(0, 0, 160) }
                Button("Amber") { choose(160, 60, 0) }
                Button("White") { choose(100, 100, 100) }
            }
            channel("Red", $red)
            channel("Green", $green)
            channel("Blue", $blue)
            VStack(alignment: .leading, spacing: 8) {
                Button("Apply LED color") { model.setAntennaRGB(color) }
                    .disabled(color == .release)
                    .accessibilityIdentifier("tuning.rgb.apply")
                Button("Release to power indicator") { model.setAntennaRGB(.release) }
                    .accessibilityIdentifier("tuning.rgb.release")
            }
            .buttonStyle(.bordered)
            .disabled(model.antennaRGBBlocker != nil)
            if let blocker = model.antennaRGBBlocker {
                Text(blocker).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func choose(_ red: Double, _ green: Double, _ blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    private func channel(_ label: String, _ value: Binding<Double>) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            LabeledContent(label, value: Int(value.wrappedValue).formatted()).accessibilityHidden(true)
            Slider(value: value, in: 0...255, step: 1) { Text(label) }
                .accessibilityValue(Int(value.wrappedValue).formatted())
        }
    }
}

private func voltage(_ millivolts: UInt32) -> String { "\(millivolts.formatted()) mV" }

private func frequency(_ kiloHertz: Double) -> String {
    "\(kiloHertz.formatted(.number.precision(.fractionLength(2)))) kHz"
}

private func voltageDelta(_ current: UInt32, _ baseline: UInt32) -> String {
    let difference = Int64(current) - Int64(baseline)
    return "\(difference > 0 ? "+" : "")\(difference.formatted()) mV"
}

private extension PM5AntennaTuning.Mode {
    var displayName: String {
        switch self {
        case .lf125: return "LF 125 kHz"
        case .lf134: return "LF 134 kHz"
        case .hf: return "HF 13.56 MHz"
        }
    }
}
