import PM5DesktopCore
import SwiftUI

@MainActor
struct BuildsPage: View {
    let model: DesktopModel

    var body: some View {
        PageHeader("Firmware builds", icon: "shippingbox", detail: "Check the local updater records for the PM5 OS and the optional Bluetooth/Wi-Fi module.")
        if let status = model.status {
            buildSection(title: "PM5 operating system", image: status.pm5) {
                DashboardFact(title: "Companion wireless eligibility", value: status.wirelessEligible ? "Reviewed, BWM-enabled build" : "Not eligible")
                if let osLine = status.pm5.osLine {
                    DashboardFact(title: "OS version", value: osLine.displayText, monospaced: true)
                }
            }
            buildSection(title: "Bluetooth/Wi-Fi module", image: status.bwm) {
                if let version = status.bwm.imageVersion { DashboardFact(title: "Image version", value: version.displayText) }
                if let method = status.bwm.method { DashboardFact(title: "Source", value: method.displayText) }
            }
        } else {
            DashboardEmpty(title: "No build status yet", icon: "shippingbox",
                           description: "Choose a trusted checkout and refresh to see what is ready locally.")
        }
        WorkbenchSection(title: "Local preparation") {
            Text("Build from the existing proxmark3 sources and installed toolchain, or select their bundled BWM image. "
                 + "Neither action opens USB. If sources are missing, follow the PM5-Updates setup instructions first.")
                .font(.callout).foregroundStyle(.secondary)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { buildActions }
                VStack(alignment: .leading, spacing: 10) { buildActions }
            }
            .disabled(!model.canUseUpdater)
        }
    }

    private var buildActions: some View {
        Group {
            Button { model.refreshStatus() } label: { Label("Refresh Builds", systemImage: "arrow.clockwise") }
                .buttonStyle(.borderedProminent)
            Button("Build PM5 OS locally") { model.prepare(.build) }
            Button("Select bundled BWM") { model.prepare(.bundledBWM) }
        }
    }

    private func buildSection<Content: View>(title: String, image: BuildStatus.Image,
                                             @ViewBuilder content: () -> Content) -> some View {
        WorkbenchSection(title: title) {
            StatusBadge(title: image.stateTitle, positive: image.isPrepared)
            content()
            if let commit = image.sourceCommit { DashboardFact(title: "Local source revision", value: commit.displayText, monospaced: true) }
            if let digest = image.sha256 { DashboardFact(title: "SHA-256", value: digest, monospaced: true) }
        }
    }
}

@MainActor
struct TransferPage: View {
    @Bindable var model: DesktopModel

    var body: some View {
        PageHeader("Send to iPhone", icon: "iphone.and.arrow.right.outward",
                   detail: "Prepare the Companion wireless firmware export. Desktop never uploads files or opens a listener.")
        WorkbenchSection(title: "Export from this checkout") {
            Text("Desktop runs export-os for a reviewed, BWM-enabled build and validates the export against its SHA-256. The original USB ELF stays untouched.")
                .font(.callout).foregroundStyle(.secondary)
            Toggle("Also include the selected BWM image", isOn: $model.includeBWM)
                .disabled(!model.canUseUpdater || model.status?.bwm.isPrepared != true)
            if model.status?.bwm.isPrepared == true, let version = model.status?.bwm.imageVersion {
                Text("Selected BWM image: \(version.displayText)").font(.caption).foregroundStyle(.secondary)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { transferActions }
                VStack(alignment: .leading, spacing: 10) { transferActions }
            }
            if model.status?.wirelessEligible != true {
                Text("Refresh Builds and prepare a reviewed, BWM-enabled PM5 OS first.").font(.caption).foregroundStyle(.secondary)
            }
        }
        if let transfer = model.transfer {
            WorkbenchSection(title: "Ready to transfer") {
                DashboardFact(title: "Validated files", value: transfer.urls.map(\.lastPathComponent).joined(separator: "\n"), monospaced: true)
                DashboardFact(title: "OS SHA-256", value: transfer.sha256, monospaced: true)
                ForEach(transfer.urls, id: \.self) { url in
                    Button { model.revealFirmware(url) } label: {
                        Label("Reveal \(url.lastPathComponent) in Finder", systemImage: "folder")
                    }
                    .disabled(!model.canUseUpdater)
                }
                Text("In Finder, use Share → AirDrop to send the selected file. On iPhone, open the Device tab in "
                     + "PM5 Companion and select the file in the corresponding firmware update section.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        } else {
            DashboardEmpty(title: "No export selected", icon: "arrow.up.doc",
                           description: "Create a validated export, then reveal it in Finder to transfer it locally.")
        }
    }

    private var transferActions: some View {
        Group {
            Button { model.exportFirmware() } label: { Label("Create Wireless Export", systemImage: "square.and.arrow.up") }
                .buttonStyle(.borderedProminent)
                .disabled(!model.canUseUpdater || model.status?.wirelessEligible != true
                          || (model.includeBWM && model.status?.bwm.isPrepared != true))
            Button("Refresh Builds") { model.refreshStatus() }.disabled(!model.canUseUpdater)
        }
    }
}
