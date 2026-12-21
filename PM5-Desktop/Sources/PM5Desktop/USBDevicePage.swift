import PM5DesktopCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct USBDevicePage: View {
    @Bindable var model: DesktopModel
    @State private var review: FlashReview?
    @State private var saving = false
    @State private var report = DeviceReport(text: "")

    var body: some View {
        PageHeader("USB device", icon: "cable.connector", detail: "Inspect a directly connected PM5 and verify exactly what a staged update would write.")
        WorkbenchSection(title: "Direct connection") {
            Text("Disconnect PM5 Companion, close other Proxmark clients, and stop any terminal updater before opening USB here.")
                .font(.callout).foregroundStyle(.secondary)
            if model.checkout != nil || model.demo {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) { portActions }
                    VStack(alignment: .leading, spacing: 12) { portActions }
                }
            }
            if model.checkout == nil && !model.demo {
                DashboardEmpty(title: "No checkout selected", icon: "folder",
                               description: "Choose your trusted PM5 checkout in the toolbar. USB is idle until you ask for a read.")
            } else if model.ports?.isEmpty == true {
                DashboardEmpty(title: "No USB device found", icon: "cable.connector",
                               description: "Connect a PM5 over USB and refresh the port list.")
            } else if model.ports == nil {
                Text("USB has not been checked in this session.").foregroundStyle(.secondary)
            }
        }
        if let device = model.device { telemetry(device) }
        if model.checkout != nil || model.demo { updateSection }
    }

    private var portActions: some View {
        Group {
            Button { model.refreshPorts() } label: { Label("Refresh USB ports", systemImage: "arrow.clockwise") }
                .disabled(!model.canUseUpdater)
            if let ports = model.ports, !ports.isEmpty {
                Picker("USB port", selection: $model.port) {
                    Text("Select a port").tag(nil as USBPort?)
                    ForEach(ports, id: \.self) { port in Text(port.rawValue).tag(Optional(port)) }
                }
                .frame(maxWidth: 330)
                .disabled(!model.canUseUpdater)
                Button { model.readDevice() } label: { Label("Read device", systemImage: "waveform.path") }
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canUseUpdater || model.port == nil)
            }
        }
    }

    private func telemetry(_ device: DeviceSnapshot) -> some View {
        WorkbenchSection(title: "Hardware snapshot") {
            HStack {
                StatusBadge(title: device.usablePM5 ? "PM5 · nonce verified" : "PM5 not confirmed",
                            positive: device.usablePM5)
                Spacer()
                Button("Export redacted report…") {
                    report = DeviceReport(text: device.redactedReport)
                    saving = true
                }
                .disabled(model.busy != nil)
            }
            Divider()
            DashboardFact(title: "Running OS", value: device.osLine?.displayText ?? "Not reported", monospaced: true)
            DashboardFact(title: "Bootrom · read only", value: device.bootromLine?.displayText ?? "Not reported", monospaced: true)
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155), alignment: .topLeading)], alignment: .leading, spacing: 14) {
                DashboardFact(title: "BWM version", value: device.bwmVersion?.displayText ?? "Not reported")
                DashboardFact(title: "BWM support",
                              value: device.capabilities.map { $0.hasBWM ? "Reported" : "Not reported" } ?? "Unknown")
                DashboardFact(title: "Battery", value: batteryText(device.battery))
                if let battery = device.battery, battery.charge != nil {
                    DashboardFact(title: "Battery telemetry", value: "\(battery.voltageMV) mV · \(battery.currentMA) mA · \(battery.temperatureC.formatted()) °C")
                }
                if let capabilities = device.capabilities {
                    let bands = [(capabilities.hasHFA, "HF-A"), (capabilities.hasISO15693, "ISO 15693"), (capabilities.hasLF, "LF")]
                        .filter { $0.0 }.map { $0.1 }
                    DashboardFact(title: "Reported bands", value: bands.isEmpty ? "None reported" : bands.joined(separator: " · "))
                }
            }
        }
        .fileExporter(isPresented: $saving, document: report, contentType: .plainText, defaultFilename: "PM5-redacted-device-report") { result in
            if case .failure(let error) = result { model.error = error.localizedDescription }
        }
    }

    private var updateSection: some View {
        WorkbenchSection(title: "Staged update · USB only") {
            Text("The updater writes and verifies the PM5 OS, then handles FPGA and BWM if needed. "
                 + "Desktop never writes the bootrom or overrides the BWM battery check.")
                .font(.callout).foregroundStyle(.secondary)
            if let plan = model.plan {
                DashboardFact(title: "Review target", value: plan.port.rawValue, monospaced: true)
                FlashDigests(plan: plan)
                ScrollView {
                    Text(plan.preview.displayText).font(.caption.monospaced()).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(height: 146)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                Button("Review and apply…") { review = FlashReview(plan: plan) }
                    .buttonStyle(.borderedProminent).disabled(!model.canUseUpdater)
            } else {
                Button("Generate dry-run preview") { model.preview() }
                    .disabled(!model.canUseUpdater || model.ports?.count != 1 || model.device?.usablePM5 != true)
                if model.ports?.count != 1 || model.device?.usablePM5 != true {
                    Text("Connect exactly one PM5 and read its USB telemetry before previewing.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $review) { review in
            FlashReviewSheet(plan: review.plan) { acknowledged in model.apply(review.plan, acknowledged: acknowledged) }
        }
    }

    private func batteryText(_ battery: DeviceSnapshot.Battery?) -> String {
        guard let battery, let charge = battery.charge else { return "Unavailable" }
        return "\(charge)%" + (battery.charging ? " · Charging" : "")
    }
}

private struct FlashReview: Identifiable {
    let plan: USBApplyPlan
    var id: USBPort { plan.port }
}

private struct FlashReviewSheet: View {
    let plan: USBApplyPlan
    let apply: (Bool) -> Void
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PageHeader("Apply staged update?", icon: "exclamationmark.shield",
                       detail: "Keep the only connected PM5 plugged in and powered. The updater rechecks the target and plan before writing.")
            DashboardFact(title: "Exact USB target", value: plan.port.rawValue, monospaced: true)
            if let running = plan.runningOS { DashboardFact(title: "Running OS", value: running.displayText) }
            FlashDigests(plan: plan)
            ScrollView {
                Text(plan.preview.displayText).font(.caption.monospaced()).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            }
            .frame(height: 160)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            Toggle("I disconnected Companion, closed other Proxmark clients, and stopped terminal updaters.", isOn: $acknowledged)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Apply Firmware", role: .destructive) { apply(acknowledged); dismiss() }
                    .buttonStyle(.borderedProminent).disabled(!acknowledged)
            }
        }
        .padding(24)
        .frame(width: 590)
    }
}

private struct FlashDigests: View {
    let plan: USBApplyPlan

    var body: some View {
        if let digest = plan.status.pm5.sha256 { DashboardFact(title: "OS SHA-256", value: digest, monospaced: true) }
        if let digest = plan.fpgaSHA256 { DashboardFact(title: "FPGA SHA-256", value: digest, monospaced: true) }
        if let digest = plan.status.bwm.sha256, plan.includesBWM {
            DashboardFact(title: "BWM SHA-256", value: digest, monospaced: true)
        }
    }
}

private struct DeviceReport: FileDocument {
    static let readableContentTypes: [UTType] = []
    static let writableContentTypes: [UTType] = [.plainText]
    let text: String
    init(text: String) { self.text = text }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents, data.count <= 4_096,
              let text = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadCorruptFile) }
        self.text = text
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: Data(text.utf8))
    }
}
