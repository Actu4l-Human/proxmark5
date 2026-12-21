import Charts
import SwiftUI

@MainActor
struct PM5DeviceDashboardView: View {
    @ObservedObject var model: PM5ViewModel

    var body: some View {
        NavigationLink {
            PM5DeviceReportView(model: model)
        } label: {
            Label("Health, firmware and history", systemImage: "heart.text.square")
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        }
        .accessibilityIdentifier("dashboard.open")
    }
}

@MainActor
private struct PM5DeviceReportView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var historyToClear: PM5DeviceContext?

    var body: some View {
        PM5Page {
            healthCard
            firmwareCard
            if let device = model.connectedDeviceContext {
                let samples = model.dashboard.batteryHistory(for: device)
                PM5DashboardBatteryView(battery: model.battery, samples: samples)
                receiptsCard(for: device, hasBatteryHistory: !samples.isEmpty)
            } else {
                PM5Card(title: "Local history") {
                    Text("Connect to a PM5 to see the battery history and update receipts for that connection.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Device report")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("Clear this connection’s history?", isPresented: Binding(
            get: { historyToClear != nil }, set: { if !$0 { historyToClear = nil } }), titleVisibility: .visible) {
            Button("Clear battery history and update receipts", role: .destructive) {
                if let device = historyToClear, device == model.connectedDeviceContext,
                   !model.isBusy, model.radioMode == .none {
                    model.dashboard.clearHistory(for: device)
                }
                historyToClear = nil
            }
        } message: {
            Text("Only this app’s local history is removed. The PM5 and pending update records are not changed.")
        }
    }

    private var healthCard: some View {
        PM5Card(title: "Connection health") {
            Button {
                model.refreshDeviceHealth()
            } label: {
                Label("Refresh health", systemImage: "arrow.clockwise")
            }
            .buttonStyle(.borderedProminent)
            .accessibilityIdentifier("dashboard.refresh")
            .disabled(!model.canRefreshDeviceHealth)

            Group {
                if let health = model.dashboard.health {
                    let latency = health.roundTripMilliseconds.formatted(.number.precision(.fractionLength(1)))
                    Text("Ping round trip: \(latency) ms")
                    switch health.capabilitiesCheck {
                    case .matches(let version):
                        Text("Capabilities v\(version) match this session.")
                        if !health.completed {
                            Text("The firmware or battery read did not finish.").foregroundStyle(.orange)
                        }
                    case .changed:
                        Text("Capabilities changed. Reconnect before device operations.").foregroundStyle(.orange)
                    case .unavailable:
                        Text("Capabilities could not be validated. Reconnect before device operations.")
                            .foregroundStyle(.orange)
                    }
                    Text(health.finishedAt, style: .relative).font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Time since last check")
                } else if model.isBusy && model.progress == "Checking device health" {
                    ProgressView("Checking device health…")
                } else {
                    Text(model.isConnected ? "Refresh to check link response and firmware."
                         : "Connect to a PM5 to check link response and firmware.")
                        .foregroundStyle(.secondary)
                }
            }
            .font(.subheadline)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("dashboard.health")
            Text("Read-only check. It does not turn on the RF field or test radio performance.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var firmwareCard: some View {
        let firmware = model.deviceFirmware
        return PM5Card(title: "Firmware and app") {
            firmwareRow("PM5 OS", value: firmware.osVersion, detail: review(firmware.osReview, for: "BWM updates"))
            firmwareRow("Bootrom", value: firmware.bootrom,
                        detail: review(firmware.bootromReview, for: "wireless OS updates"))
            firmwareRow("FPGA usercode", value: firmware.fpgaUsercode.map(Self.formatUsercode),
                        detail: comparison(firmware.fpgaComparison,
                                           expected: Self.formatUsercode(PM5DeviceFirmware.bundledFPGAUsercode)))
                .accessibilityIdentifier("dashboard.fpga")
            firmwareRow("BWM (last reported)", value: firmware.bwmVersion,
                        detail: comparison(firmware.bwmComparison, expected: PM5DeviceFirmware.bundledBWMVersion))
            firmwareRow("PM5 Companion", value: companionVersion)
            Text("FPGA and BWM are compared with the bundle reviewed at \(PM5DeviceFirmware.comparisonRevision). " +
                 "This is not an online update check or a verification of installed firmware bytes.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var companionVersion: String? {
        let bundle = Bundle.main
        guard let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else {
            return nil
        }
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        return build.map { "\(version) (build \($0))" } ?? version
    }

    private func firmwareRow(_ label: String, value: String?, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(.subheadline.weight(.semibold))
            Text(value ?? "Not reported").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .foregroundStyle(value == nil ? Color.secondary : Color.primary)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }

    private static func formatUsercode(_ usercode: UInt32) -> String { String(format: "0x%08X", usercode) }

    private func review(_ state: PM5DeviceFirmware.Review, for purpose: String) -> String? {
        switch state {
        case .listed: return "Reported build is on the reviewed list for \(purpose)."
        case .notListed: return "Reported build is not on the reviewed list for \(purpose)."
        case .unreported: return nil
        }
    }

    private func comparison(_ state: PM5DeviceFirmware.Comparison, expected: String) -> String? {
        switch state {
        case .matches: return "Matches reviewed bundle (\(expected))."
        case .differs: return "Differs from reviewed bundle (\(expected))."
        case .unreported: return nil
        }
    }

    private func receiptsCard(for device: PM5DeviceContext, hasBatteryHistory: Bool) -> some View {
        let receipts = model.dashboard.updateHistory(for: device)
        return PM5Card(title: "Update receipts") {
            if receipts.isEmpty {
                Text("No update receipts for this connection yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(receipts) { receipt in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(receipt.version.map { "\(receipt.component.rawValue) · \($0)" } ?? receipt.component.rawValue)
                            .font(.subheadline.weight(.semibold))
                        Text(receipt.outcome).font(.subheadline)
                        Text(receipt.date, format: .dateTime.month().day().hour().minute())
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Text("This app shows up to 30 days of local history, grouped by connection rather than hardware serial number.")
                .font(.caption).foregroundStyle(.secondary)
            if !receipts.isEmpty || hasBatteryHistory {
                Button("Clear local history…", role: .destructive) { historyToClear = device }
                    .font(.caption)
                    .disabled(model.isBusy || model.radioMode != .none)
            }
        }
        .accessibilityIdentifier("dashboard.receipts")
    }
}

private struct PM5DashboardBatteryView: View {
    let battery: PM5Battery?
    let samples: [PM5BatterySample]

    var body: some View {
        PM5Card(title: "Battery health") {
            if let battery, PM5BatteryAnalytics.hasValidCharge(battery) {
                Text("\(battery.chargePercent)% charge").font(.title2.weight(.semibold)).monospacedDigit()
                Text("\(battery.voltageMillivolts) mV · \(battery.currentMilliamps) mA · \(battery.temperatureCelsius, specifier: "%.1f") °C")
                    .font(.caption).foregroundStyle(.secondary)
                if battery.chargingState == 1 || battery.chargingState == 2 {
                    Text("Charging").font(.caption).foregroundStyle(.secondary)
                } else if battery.chargingState == 3 {
                    Text("Charge complete").font(.caption).foregroundStyle(.secondary)
                } else if battery.chargingState == 0 && battery.currentMilliamps < 0 {
                    Text("Discharging").font(.caption).foregroundStyle(.secondary)
                }
                if let health = PM5BatteryAnalytics.capacityHealthPercent(battery) {
                    Text("Gauge capacity health: \(health)% of design capacity").font(.subheadline)
                    let capacity = "\(battery.fullCapacityMilliampHours) mAh full"
                    Text("\(capacity) · \(battery.designCapacityMilliampHours) mAh design")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Capacity health unavailable.").font(.caption).foregroundStyle(.secondary)
                }
                if battery.chargerFault != 0 {
                    Text("The charger reports a fault.").font(.caption).foregroundStyle(.orange)
                }
                if let minutes = PM5BatteryAnalytics.remainingMinutes(battery) {
                    let duration: Duration = .seconds(minutes * 60)
                    let estimate = duration.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
                    Text("About \(estimate) at the observed draw").font(.subheadline)
                    Text("An estimate from one reading; runtime changes with load.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Runtime estimate requires a valid reading while the battery is discharging.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("No valid battery reading in this session.").font(.caption).foregroundStyle(.secondary)
            }
            Divider()
            Text("Charge history").font(.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
            if samples.isEmpty {
                Text("No charge samples for this connection yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                chart
                DisclosureGroup("Reading details") {
                    ForEach(samples.indices.reversed(), id: \.self) { index in
                        let sample = samples[index]
                        VStack(alignment: .leading, spacing: 3) {
                            Text(sample.date, format: .dateTime.month().day().hour().minute())
                                .font(.caption.weight(.semibold))
                            Text("\(sample.chargePercent)% · \(sample.currentMilliamps) mA · \(sample.temperatureCelsius, specifier: "%.1f") °C")
                            if let health = sample.healthPercent { Text("Capacity health: \(health)%") }
                        }
                        .font(.caption).monospacedDigit()
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
                Text("Recorded during device reads, at most once every five minutes.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var chart: some View {
        Chart(samples.indices, id: \.self) { index in
            let sample = samples[index]
            PointMark(x: .value("Date", sample.date), y: .value("Charge", sample.chargePercent))
                .accessibilityLabel(Text(sample.date, format: .dateTime.month().day().hour().minute()))
                .accessibilityValue("\(sample.chargePercent) percent")
        }
        .chartYScale(domain: 0...100)
        .chartYAxisLabel("Charge (%)")
        .frame(minHeight: 140)
        .accessibilityLabel("Battery charge history")
        .accessibilityIdentifier("dashboard.battery.chart")
    }
}
