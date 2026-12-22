import PM5DesktopCore
import SwiftUI

@MainActor
struct DevicePage: View {
    let model: DesktopModel
    @State private var reviewing: ReviewedPlan?
    @State private var report = TextReport(text: "")
    @State private var isSaving = false

    var body: some View {
        // The PM5 restarts during an update, so "No PM5 connected" would be alarming and wrong.
        if model.activity?.update == nil {
            if !model.demo, let checkout = model.checkout, model.news.checkout == checkout {
                firmwareNotice(model.news.notice)
            }
            WorkbenchSection {
                headline
                if let check = model.check { PartsTable(parts: check.parts) }
            }
            .sheet(item: $reviewing) { review in
                InstallSheet(check: review.check, plan: review.plan) { model.apply(review.plan, acknowledged: $0) }
            }
            if !model.verification.isEmpty { verification }
            if let check = model.check { details(check) }
        }
    }

    @ViewBuilder private func firmwareNotice(_ notice: DesktopFirmwareNews.Notice) -> some View {
        if !notice.isEmpty {
            WorkbenchSection(title: "Firmware news") {
                if notice.reviewedUpdate != nil {
                    Text("Newer reviewed firmware is available. Update your firmware folder to use it.")
                }
                if let release = notice.officialRelease {
                    Text("Official release \(release.tag) is newer than your folder’s review. It isn’t ready to install here.")
                }
                HStack {
                    Button("View Firmware") { model.page = .firmware }
                    Button("Dismiss") { model.news.dismissNotice() }
                        .accessibilityLabel("Dismiss firmware notice")
                }
            }
        }
    }

    @ViewBuilder private var headline: some View {
        switch model.deviceState {
        case .noDevice:
            Headline(title: "No PM5 connected", detail: "Plug it into this Mac with the USB port next to its button.") {}
        case .severalDevices:
            Headline(title: "More than one PM5 connected", detail: "Unplug the others to check or update one.") {}
        case .needsFolder:
            Headline(title: "PM5 connected",
                     detail: "To check its firmware, choose the folder that contains PM5-Updates. You can use the Tags page without it.") {
                FolderActions(model: model)
            }
        case .unchecked:
            Headline(title: "PM5 connected", detail: "Check whether its firmware is up to date. Nothing is written.") {
                checkButton("Check for Update").buttonStyle(.borderedProminent)
            }
        case .blocked(let reason):
            Headline(title: "Can’t update yet", detail: reason) { checkButton("Check Again") }
        case .current:
            Headline(title: "Up to date", detail: summary) { checkButton("Check Again") }
        case .older(let plan):
            Headline(title: "The prepared firmware is older", detail: "This PM5 already runs a newer version. \(summary)") {
                checkButton("Check Again")
                reviewButton("Review Downgrade…", plan)
            }
        case .update(let plan):
            Headline(title: "Update available", detail: summary) {
                checkButton("Check Again")
                reviewButton("Review Update…", plan).buttonStyle(.borderedProminent)
            }
        }
    }

    private var summary: String {
        guard let check = model.check else { return "" }
        let battery = check.device.battery.flatMap { battery in
            battery.charge.map { "Battery \($0)%" + (battery.charging ? ", charging" : "") }
        }
        return [battery, "checked at \(check.date.formatted(date: .omitted, time: .shortened))"].compactMap { $0 }.joined(separator: " · ")
    }

    private func checkButton(_ title: String) -> some View {
        Button(title) { model.checkForUpdate() }.disabled(!model.canUseUpdater)
    }

    private func reviewButton(_ title: String, _ plan: USBApplyPlan) -> some View {
        Button(title) { if let check = model.check { reviewing = ReviewedPlan(check: check, plan: plan) } }
            .disabled(!model.canUseUpdater)
    }

    private var verification: some View {
        WorkbenchSection(title: model.verification.contains { $0.state == .fail }
                         ? "This PM5 doesn’t match the prepared firmware" : "This PM5 matches the prepared firmware") {
            ForEach(model.verification) { check in
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(check.name)
                        Text(check.detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } icon: {
                    switch check.state {
                    case .pass: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Matches")
                    case .fail: Image(systemName: "xmark.octagon.fill").foregroundStyle(.red).accessibilityLabel("Doesn’t match")
                    case .skip: Image(systemName: "minus.circle").foregroundStyle(.secondary).accessibilityLabel("Not checked")
                    case .info: Image(systemName: "info.circle").foregroundStyle(.secondary).accessibilityHidden(true)
                    }
                }
            }
            Text("This compares the versions the PM5 reports. It doesn’t read the installed firmware back.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private func details(_ check: DeviceCheck) -> some View {
        WorkbenchSection(title: "This PM5") {
            if let blocker = check.device.wirelessUpdateBlocker {
                Caution("OS updates from the iPhone app aren’t available. " + blocker)
            } else {
                Label("Can install OS updates from the iPhone app", systemImage: "iphone.gen3.radiowaves.left.and.right").font(.callout)
            }
            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 10) {
                    DashboardFact(title: "USB port", value: check.device.port.rawValue, monospaced: true)
                    DashboardFact(title: "Running OS", value: check.device.osLine?.displayText ?? "Not reported", monospaced: true)
                    DashboardFact(title: "Bootrom", value: check.device.bootromLine?.displayText ?? "Not reported", monospaced: true)
                    if let battery = check.device.battery, battery.charge != nil {
                        DashboardFact(title: "Battery", value: "\(battery.voltageMV) mV · \(battery.currentMA) mA · "
                                      + "\(battery.temperatureC.formatted()) °C · health \(battery.healthPercent)%")
                    }
                }
                .padding(.top, 6)
            }
            HStack {
                Button("Verify Firmware") { model.verify() }.disabled(!model.canUseUpdater)
                Button("Save Report…") {
                    report = TextReport(text: check.device.redactedReport)
                    isSaving = true
                }
                .help("Versions and battery only. Leaves out the USB port and anything that identifies this PM5.")
                if case .current(let plan) = model.deviceState { reviewButton("Reinstall…", plan) }
            }
        }
        .fileExporter(isPresented: $isSaving, document: report, contentType: .plainText, defaultFilename: "PM5-device-report") {
            if case .failure(let error) = $0 { model.fail("Couldn’t save the report", error) }
        }
    }
}

private struct ReviewedPlan: Identifiable {
    let check: DeviceCheck
    let plan: USBApplyPlan
    var id: USBPort { plan.port }
}

private struct PartsTable: View {
    let parts: [DeviceCheck.Part]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 8) {
            GridRow {
                ForEach(["Part", "Running", "Prepared", "Result"], id: \.self) {
                    Text($0).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            ForEach(parts) { part in
                Divider()
                GridRow {
                    Text(part.name).fixedSize(horizontal: false, vertical: true)
                    Text(part.running ?? "Not reported").foregroundStyle(part.running == nil ? .secondary : .primary).textSelection(.enabled)
                    Text(part.prepared ?? "—").foregroundStyle(part.prepared == nil ? .secondary : .primary).textSelection(.enabled)
                    Text(part.result.rawValue)
                        .fontWeight([.update, .rebuild, .older].contains(part.result) ? .semibold : .regular)
                        .foregroundStyle([.update, .rebuild, .older, .current].contains(part.result) ? .primary : .secondary)
                }
            }
        }
    }
}

private struct InstallSheet: View {
    let check: DeviceCheck
    let plan: USBApplyPlan
    let install: (_ acknowledged: Bool) -> Void
    @State private var acknowledged = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(check.wouldDowngrade ? "Install older firmware?" : check.isCurrent ? "Reinstall this firmware?" : "Install this update?")
                .font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            PartsTable(parts: check.parts.filter { $0.result != .neverWritten })
            Text("The PM5 OS is always written. The PM5 restarts during the update, so keep it plugged in until it finishes.")
                .fixedSize(horizontal: false, vertical: true)
            if check.parts.contains(where: { $0.result == .afterOS }) {
                Caution("The running OS can’t see a Bluetooth/Wi-Fi module, so it’s checked after the new OS is installed. "
                        + "The update stops there if the module doesn’t answer, or if its battery is below 50% or can’t be read. "
                        + "If this PM5 has no module, cancel and prepare firmware without it in Terminal: ./update.py build-pm5 --base-only")
            }
            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 8) {
                    DashboardFact(title: "USB port", value: plan.port.rawValue, monospaced: true)
                    if let digest = plan.status.pm5.sha256 { DashboardFact(title: "OS SHA-256", value: digest, monospaced: true) }
                    if let digest = plan.fpgaSHA256 { DashboardFact(title: "FPGA SHA-256", value: digest, monospaced: true) }
                    if plan.includesBWM, let digest = plan.status.bwm.sha256 {
                        DashboardFact(title: "Module SHA-256", value: digest, monospaced: true)
                    }
                    ScrollView {
                        Text(plan.preview.displayText).font(.caption.monospaced()).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(8)
                    }
                    .frame(height: 120)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                }
                .padding(.top, 6)
            }
            Toggle("The iPhone app is disconnected and no other Proxmark program is using this PM5", isOn: $acknowledged)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Install Firmware") {
                    install(acknowledged)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).disabled(!acknowledged)
            }
        }
        .padding(22)
        .frame(width: 600)
    }
}
