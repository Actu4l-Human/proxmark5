import AppKit
import PM5DesktopCore
import PM5Wire
import SwiftUI

/// The USB connection and what the last operation reported, shown on every page that uses the PM5 directly.
@MainActor
struct ConnectionSection: View {
    @Bindable var model: DesktopModel
    /// What this page does with the PM5, shown before it is connected.
    let purpose: String

    private var session: PM5USBSession { model.session }

    var body: some View {
        WorkbenchSection {
            connection
            if let notice = session.notice {
                Label { Text(notice) } icon: { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green) }
            }
            if let problem = session.problem {
                Caution(problem)
                if let backup = session.backup { BackupButton(url: backup) }
            }
        }
    }

    @ViewBuilder private var connection: some View {
        switch session.state {
        case .connected:
            Headline(title: "PM5 connected", detail: connectedDetail) {
                Button("Disconnect") { model.disconnect() }.disabled(session.operation?.canStop == false)
            }
        case .connecting:
            HStack { ProgressView().controlSize(.small); Text("Connecting…").font(.headline) }
        case .disconnected:
            Headline(title: model.ports.isEmpty ? "No PM5 connected" : "Use your PM5 from this Mac",
                     detail: model.ports.isEmpty ? "Plug it into this Mac with the USB port next to its button."
                        : "\(purpose) Disconnect the iPhone app from this PM5 first.") {
                if model.ports.count > 1 {
                    Picker("PM5", selection: $model.port) {
                        Text("Choose a PM5").tag(nil as USBPort?)
                        ForEach(model.ports, id: \.self) { Text($0.rawValue.replacingOccurrences(of: "/dev/cu.", with: "")).tag(Optional($0)) }
                    }
                    .labelsHidden().frame(maxWidth: 200)
                }
                Button("Connect") { model.connect() }.buttonStyle(.borderedProminent).disabled(!model.canConnect)
            }
        }
    }

    private var connectedDetail: String {
        PM5Capabilities.line("OS", in: session.osVersion ?? "").map { "OS \($0.firmwareVersion)" } ?? "Ready to use"
    }
}

/// The operation the PM5 is busy with, and a way to stop it when that is safe.
struct OperationRow: View {
    let operation: PM5USBSession.Operation
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 2) {
                Text(operation.title + "…")
                if !operation.progress.isEmpty { Text(operation.progress).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer()
            if operation.canStop { Button("Stop", action: stop).keyboardShortcut(.cancelAction) }
        }
    }
}

struct BackupButton: View {
    let url: URL

    var body: some View {
        Button("Show Backup in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            .help("The tag’s memory before the last write")
    }
}
