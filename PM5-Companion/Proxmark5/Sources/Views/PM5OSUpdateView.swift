import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PM5OSUpdateView: View {
    @ObservedObject var model: PM5ViewModel
    @State private var showingImporter = false
    @State private var confirmingWrite = false
    @State private var retrying = false

    var body: some View {
        @Bindable var state = model.osFlash
        let blocker = model.osFlashBlocker
        PM5Card(title: "PM5 OS update") {
            Text("Write a reviewed, BWM-enabled OS over Wi-Fi or Bluetooth. "
                 + "The bootrom, FPGA and BWM firmware are not updated here.")
                .font(.subheadline)
            Text("Requires a reviewed bootrom installed over USB with PM5-Updates. "
                 + "If an update is interrupted the PM5 stays in bootloader mode while powered; "
                 + "recovery after a power loss needs USB.")
                .font(.caption).foregroundStyle(.secondary)

            Button("Choose PM5 OS file…") { showingImporter = true }
                .disabled(model.isBusy || state.isImporting)
                .accessibilityIdentifier("osflash.choose")
            if state.isImporting { ProgressView("Reading and checking image…") }
            if let image = state.image, let digest = state.imageSHA256 {
                Text(state.filename).font(.callout).textSelection(.enabled)
                Text("\(state.sectorCount) sectors · \(image.label)").font(.caption)
                Text("SHA-256: \(digest)")
                    .font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                TextField("Paste OS SHA-256 from your Mac", text: $state.expectedSHA256)
                    .font(.system(.caption, design: .monospaced))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .disabled(state.isRunning)
                if let matches = state.digestMatches {
                    if matches {
                        Label("Matches the selected image", systemImage: "checkmark.seal.fill")
                    } else {
                        Label("Does not match the selected image", systemImage: "xmark.octagon.fill")
                    }
                }
            }
            if state.isRunning {
                ProgressView(value: Double(state.sectorsWritten), total: Double(state.sectorCount)) {
                    Text("OS sectors written")
                }
            } else {
                Button("Update PM5 OS…") {
                    retrying = false
                    confirmingWrite = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(blocker != nil)
                .accessibilityIdentifier("osflash.start")
                if let blocker { PM5WarningText(blocker) }
            }
            Text(state.message)
                .font(.caption).foregroundStyle(state.isInterrupted && !state.isRunning ? Color.orange : .secondary)
                .accessibilityIdentifier("osflash.message")
            if state.isInterrupted, !state.isRunning, let entry = state.record {
                Divider()
                Text("Retry on \(entry.device.description)").font(.subheadline.weight(.semibold))
                Text("Make sure this is the same PM5. An endpoint is not proof of device identity.")
                    .font(.caption).foregroundStyle(.secondary)
                Button("Retry interrupted update") {
                    retrying = true
                    confirmingWrite = true
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.osFlashRetryBlocker != nil)
                .accessibilityIdentifier("osflash.retry")
                if let reason = model.osFlashRetryBlocker, reason != blocker {
                    PM5WarningText(reason)
                }
                Button("Dismiss record", role: .destructive) { model.dismissOSFlashRecord() }
                    .disabled(model.isBusy || model.isVaultBusy)
            }
        }
        .fileImporter(isPresented: $showingImporter, allowedContentTypes: [.data]) { result in
            switch result {
            case .success(let url): model.importOSImage(from: url)
            case .failure(let error): model.errorText = error.localizedDescription
            }
        }
        .onChange(of: model.connectionEpoch) { confirmingWrite = false }
        .confirmationDialog("Replace the PM5 operating system?", isPresented: $confirmingWrite, titleVisibility: .visible) {
            Button("Write \(state.filename)", role: .destructive) {
                if retrying { model.retryOSFlash() } else { model.startOSFlash() }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("The PM5 restarts into its bootloader and this connection is reopened several times. "
                 + "Keep the PM5 powered and within range and keep this app open: leaving the app stops the update. "
                 + "If writing is interrupted, keep the PM5 powered and use Retry. After power loss you may need USB recovery.")
        }
    }
}
