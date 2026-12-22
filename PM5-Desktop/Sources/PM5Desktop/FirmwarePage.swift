import AppKit
import PM5DesktopCore
import SwiftUI

@MainActor
struct FirmwarePage: View {
    @Bindable var model: DesktopModel
    @State private var confirmingDownload = false

    var body: some View {
        if let status = model.status {
            WorkbenchSection {
                headline(status)
                images(status)
            }
            .confirmationDialog("Download the reviewed firmware sources?", isPresented: $confirmingDownload) {
                Button("Download and Build") { model.prepare(model.missingSteps ?? []) }
            } message: {
                Text("This downloads about 120 MB from the official projects on GitHub into your firmware folder, then builds it. "
                     + "Nothing is written to a PM5.")
            }
            if status.wirelessEligible { handoff(status) }
            maintenance
        } else if model.checkout == nil {
            WorkbenchSection {
                Headline(title: "Choose your firmware folder",
                         detail: "The folder that contains PM5-Updates. PM5 Desktop builds and checks firmware there.") {
                    FolderActions(model: model)
                }
            }
        } else if model.activity == nil {
            WorkbenchSection {
                Headline(title: "Firmware status unknown", detail: "The updater’s records haven’t been read yet.") {
                    Button("Read Again") { model.refreshStatus() }.disabled(!model.canUseUpdater)
                }
            }
        }
    }

    @ViewBuilder private func headline(_ status: BuildStatus) -> some View {
        if let steps = model.missingSteps {
            if steps.isEmpty {
                Headline(title: "Firmware is ready",
                         detail: status.pm5.appReviewed == false ? "This version isn’t on the iPhone app’s reviewed list, so it can only be installed over USB."
                            : "Install it from the Device page, or send it to your iPhone.") {}
            } else if status.pm5.needsDownload {
                Headline(title: "No firmware yet", detail: "Download the reviewed sources and build them on this Mac.") {
                    Button("Download and Build…") { confirmingDownload = true }
                        .buttonStyle(.borderedProminent).disabled(!model.canUseUpdater)
                }
            } else {
                Headline(title: "Firmware needs preparing", detail: "Builds the missing parts from the sources already on this Mac.") {
                    Button("Prepare Firmware") { model.prepare(steps) }
                        .buttonStyle(.borderedProminent).disabled(!model.canUseUpdater)
                }
            }
        } else {
            Headline(title: "The firmware sources were edited",
                     detail: "Files under PM5-Updates/sources have local changes, so the updater won’t build them. Undo or save those changes, then read the status again.") {
                Button("Read Again") { model.refreshStatus() }.disabled(!model.canUseUpdater)
            }
        }
    }

    private func images(_ status: BuildStatus) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 18, verticalSpacing: 8) {
                GridRow {
                    Text("PM5 OS")
                    Text(status.pm5.osLine?.firmwareVersion ?? "—").textSelection(.enabled)
                    Text(status.pm5.stateTitle).frame(maxWidth: .infinity, alignment: .leading)
                }
                Divider()
                GridRow {
                    Text("Bluetooth/Wi-Fi module")
                    Text(status.bwm.imageVersion?.displayText ?? "—").textSelection(.enabled)
                    Text(status.pm5.isPrepared && status.pm5.bwmEnabled == false ? "Not used by this build" : status.bwm.stateTitle)
                }
            }
            DisclosureGroup("Technical details") {
                VStack(alignment: .leading, spacing: 8) {
                    if let line = status.pm5.osLine { DashboardFact(title: "OS version", value: line.displayText, monospaced: true) }
                    if let commit = status.pm5.sourceCommit { DashboardFact(title: "Source revision", value: commit.displayText, monospaced: true) }
                    if let digest = status.pm5.sha256 { DashboardFact(title: "OS SHA-256", value: digest, monospaced: true) }
                    if let digest = status.bwm.sha256 { DashboardFact(title: "Module SHA-256", value: digest, monospaced: true) }
                    if let method = status.bwm.method { DashboardFact(title: "Module source", value: method.displayText) }
                }
                .padding(.top, 6)
            }
        }
    }

    private func handoff(_ status: BuildStatus) -> some View {
        WorkbenchSection(title: "Send to your iPhone") {
            Text("The iPhone app can install these files wirelessly. In the app, open Device, choose the file, then paste the SHA-256 to confirm it’s the same one.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if status.bwm.isPrepared, let version = status.bwm.imageVersion {
                Toggle("Include the Bluetooth/Wi-Fi module image (\(version.displayText))", isOn: $model.includesModule)
            }
            HStack {
                Button("AirDrop…") { model.send(.airDrop) }.buttonStyle(.borderedProminent)
                Button("Show in Finder") { model.send(.finder) }
                if let digest = status.pm5.sha256 {
                    Button("Copy OS SHA-256") { NSPasteboard.general.copy(digest) }
                        .help("Copied text also reaches a nearby iPhone that uses the same Apple Account")
                }
            }
            .disabled(!model.canUseUpdater)
        }
    }

    private var maintenance: some View {
        WorkbenchSection(title: "Maintenance") {
            ViewThatFits(in: .horizontal) {
                HStack { maintenanceButtons }
                VStack(alignment: .leading) { maintenanceButtons }
            }
            .disabled(!model.canUseUpdater)
        }
    }

    @ViewBuilder private var maintenanceButtons: some View {
        Button("Refresh") { model.refreshStatus() }
        Button("Build Again") { model.prepare([.build]) }
        Button("Update Reviewed Sources") { model.prepare([.fetchReviewed]) }
            .help("Downloads official changes up to the version this project has reviewed")
        Button("Check Tools") {
            model.runReport(.doctor, title: "Checking build tools", success: "The required build tools are installed",
                            failure: "Some build tools are missing")
        }
        Button("Check Upstream Changes") {
            model.runReport(.drift, title: "Comparing with the reviewed sources", success: "The reviewed files are unchanged",
                            failure: "The sources differ from the reviewed version")
        }
    }
}
