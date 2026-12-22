import Charts
import PM5DesktopCore
import PM5Wire
import SwiftUI

@MainActor
struct AntennaPage: View {
    @Bindable var model: DesktopModel

    @State private var baselines = Baselines()
    @State private var mode = PM5AntennaTuning.Mode.lf125

    private var session: PM5USBSession { model.session }
    private var isIdle: Bool { session.state == .connected && session.operation == nil && model.activity == nil }
    private var baselinesKey: String { model.demo ? "DemoAntennaBaselines" : "AntennaBaselines" }

    var body: some View {
        ConnectionSection(model: model, purpose: "Measure antenna voltage over USB.")
            .onAppear {
                if let bytes = model.defaults.data(forKey: baselinesKey) {
                    baselines = (try? JSONDecoder().decode(Baselines.self, from: bytes)) ?? Baselines()
                }
            }
        WorkbenchSection(title: "125 kHz antenna sweep") {
            Text("With the same setup, a higher voltage usually means the antenna is better tuned at that frequency.")
                .font(.callout).foregroundStyle(.secondary)
            Button("Measure Sweep") { session.measureAntennaSweep() }.buttonStyle(.borderedProminent).disabled(!isIdle)
            if let sweep = session.antennaSweep {
                graph(sweep, baseline: baselines.sweep)
                if let peak = sweep.peak {
                    DashboardFact(title: "Sweep peak", value: "\(peak.frequencyKHz.formatted(.number.precision(.fractionLength(1)))) kHz · \(voltage(peak.millivolts))")
                } else {
                    DashboardFact(title: "Sweep peak", value: "No measurable peak")
                }
                reading("125 kHz", sweep.lf125Millivolts, baseline: baselines.sweep?.lf125Millivolts)
                reading("13.56 MHz", sweep.hfMillivolts, baseline: baselines.sweep?.hfMillivolts)
                Button(baselines.sweep == nil ? "Save Sweep Baseline" : "Replace Sweep Baseline") {
                    update { $0.sweep = sweep }
                }
            }
            if baselines.sweep != nil {
                Button("Clear Sweep Baseline") { update { $0.sweep = nil } }
            }
        }
        WorkbenchSection(title: "Live antenna voltage") {
            if let operation = session.operation {
                OperationRow(operation: operation) { session.stop() }
            }
            HStack {
                Picker("Frequency", selection: $mode) {
                    Text("125 kHz").tag(PM5AntennaTuning.Mode.lf125)
                    Text("13.56 MHz").tag(PM5AntennaTuning.Mode.hf)
                }
                .pickerStyle(.segmented).frame(maxWidth: 250)
                Button("Start Live Readings") { session.startLiveTuning(mode) }
            }
            .disabled(!isIdle)
            let baseline = baselines.live[mode]
            if let latest = session.liveAntennaReading, latest.mode == mode {
                reading("Latest voltage", latest.millivolts, baseline: baseline)
                Button(baseline == nil ? "Save Live Baseline" : "Replace Live Baseline") {
                    update { $0.live[mode] = latest.millivolts }
                }
            } else if let baseline {
                DashboardFact(title: "Saved baseline", value: voltage(baseline))
            }
            if baseline != nil {
                Button("Clear Live Baseline") { update { $0.live[mode] = nil } }
            }
            Text("Live readings stop after 20 seconds. Baselines stay on this Mac; compare readings taken with the same setup.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func graph(_ sweep: PM5AntennaSweep, baseline: PM5AntennaSweep?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Chart {
                if let baseline {
                    ForEach(baseline.samples) { sample in
                        LineMark(x: .value("Frequency", sample.frequencyKHz), y: .value("Voltage", Int(sample.millivolts)),
                                 series: .value("Sweep", "Baseline"))
                        .lineStyle(StrokeStyle(lineWidth: 2, dash: [5, 4])).foregroundStyle(Color.secondary)
                    }
                }
                ForEach(sweep.samples) { sample in
                    LineMark(x: .value("Frequency", sample.frequencyKHz), y: .value("Voltage", Int(sample.millivolts)),
                             series: .value("Sweep", "Current"))
                    .foregroundStyle(Color.accentColor)
                }
            }
            .chartXAxisLabel("Frequency (kHz)").chartYAxisLabel("Voltage (mV)")
            .frame(height: 200)
            .accessibilityLabel("125 kilohertz tank sweep")
            if baseline != nil {
                Text("Solid: current sweep. Dashed: saved baseline.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func reading(_ label: String, _ value: UInt32, baseline: UInt32?) -> some View {
        let delta = baseline.map { Int64(value) - Int64($0) }
        let comparison = delta.map { " · \($0 > 0 ? "+" : "")\($0.formatted()) mV vs. baseline" } ?? ""
        return DashboardFact(title: label, value: voltage(value) + comparison, monospaced: true)
    }

    private func voltage(_ value: UInt32) -> String { "\(value.formatted()) mV" }

    private func update(_ change: (inout Baselines) -> Void) {
        var updated = baselines
        change(&updated)
        do {
            model.defaults.set(try JSONEncoder().encode(updated), forKey: baselinesKey)
            baselines = updated
        } catch { model.fail("Couldn’t save antenna baselines", error) }
    }

    private struct Baselines: Codable {
        var sweep: PM5AntennaSweep?
        var live: [PM5AntennaTuning.Mode: UInt32] = [:]
    }
}
