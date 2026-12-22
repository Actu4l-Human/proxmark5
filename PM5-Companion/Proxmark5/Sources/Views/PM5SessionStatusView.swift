import SwiftUI

/// Shares one pinned row with the RF controls on every navigation level.
@MainActor
struct PM5SessionStatusView: View {
    @ObservedObject var model: PM5ViewModel
    let showsDeviceShortcut: Bool
    let openDevice: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let status = model.sessionStatus
        let hasDeviceShortcut = showsDeviceShortcut && status.needsDeviceAttention
        let layout = dynamicTypeSize.isAccessibilitySize || (status.stop != .hidden && hasDeviceShortcut)
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
        layout {
            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text(status.connection)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("session.connection")
                    if let battery = status.battery {
                        Label(battery, systemImage: "battery.50")
                            .foregroundStyle(status.batteryLow ? Color.orange : Color.secondary)
                            .accessibilityLabel("PM5 battery \(battery)")
                            .accessibilityIdentifier("session.battery")
                    }
                }.font(.caption)
                Label(status.title, systemImage: symbol(for: status.tone))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(color(for: status.tone))
                    .accessibilityIdentifier("session.status")
                if !status.detail.isEmpty {
                    Text(status.detail)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let warning = status.warning, warning != status.title {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold)).foregroundStyle(.orange)
                        .accessibilityIdentifier("session.warning")
                }
                if let warning = model.interruptedTagChangeWarning {
                    PM5WarningText(warning)
                    Button("Dismiss", systemImage: "xmark.circle") { model.interruptedTagChangeWarning = nil }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Dismiss tag change warning")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if status.stop != .hidden || hasDeviceShortcut {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { actions(status, hasDeviceShortcut: hasDeviceShortcut) }
                    VStack(alignment: .leading, spacing: 8) { actions(status, hasDeviceShortcut: hasDeviceShortcut) }
                }
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.regularMaterial)
        .overlay(alignment: .bottom) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("session.strip")
    }

    @ViewBuilder
    private func actions(_ status: PM5SessionStatus, hasDeviceShortcut: Bool) -> some View {
        if status.stop != .hidden {
            Button(action: model.stopLongOperation) {
                Label(status.stop == .stopping ? "Stopping…" : "STOP", systemImage: "stop.fill")
                    .font(.subheadline.weight(.bold))
                    .fixedSize(horizontal: true, vertical: false)
                    .frame(minHeight: 44)
            }
            .buttonStyle(.borderedProminent).tint(.red)
            .disabled(status.stop != .available)
            .accessibilityLabel(status.stop == .stopping ? "Stopping RF activity" : "Stop RF activity")
            .accessibilityHint("Ends the active RF command and requests field shutdown.")
            .accessibilityIdentifier("session.stop")
        }
        if hasDeviceShortcut {
            Button(action: openDevice) {
                Text("Device").font(.subheadline).frame(minHeight: 44)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Open Device connection and recovery")
            .accessibilityIdentifier("session.device")
        }
    }

    private func symbol(for tone: PM5SessionStatus.Tone) -> String {
        switch tone {
        case .neutral: "antenna.radiowaves.left.and.right.slash"
        case .ready: "checkmark.circle.fill"
        case .working: "waveform.path"
        case .warning: "exclamationmark.triangle.fill"
        }
    }

    private func color(for tone: PM5SessionStatus.Tone) -> Color {
        switch tone {
        case .neutral: .secondary
        case .ready: .green
        case .working: .primary
        case .warning: .orange
        }
    }
}
