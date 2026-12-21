import SwiftUI

struct PM5RFRecoveryView: View {
    @ObservedObject var model: PM5ViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var selected: UUID?
    @State private var stopped = false

    var body: some View {
        NavigationStack {
            Form {
                Text("If an old endpoint is no longer reachable, stop or power off the affected PM5 before resolving its saved recovery record.")
                Picker("Saved endpoint", selection: $selected) {
                    Text("Choose a record").tag(Optional<UUID>.none)
                    ForEach(model.pendingRFRecoveries, id: \.id) { marker in
                        Text(marker.context.description).tag(Optional(marker.id))
                    }
                }
                .disabled(model.isRecoveryWorkflowBusy)
                Toggle("I have stopped or powered off the PM5 for this record", isOn: $stopped)
                    .accessibilityIdentifier("rf.recovery.acknowledge")
                Button("Resolve selected record", role: .destructive) {
                    guard let selected else { return }
                    Task {
                        if await model.resolveOrphanedRFRecord(id: selected, physicalStopConfirmed: stopped) {
                            self.selected = nil
                            stopped = false
                        }
                    }
                }
                .accessibilityIdentifier("rf.recovery.resolve")
                .disabled(selected == nil || !stopped || model.isRecoveryWorkflowBusy || model.isBusy
                          || model.isVaultBusy || model.isLifecycleTransitioning)
                Text(model.recoveryWorkflowMessage).font(.caption)
                Text("Only the selected record is removed. The link closes and fresh device validation is required before further commands. This acknowledgement does not measure RF output.").font(.caption)
            }
            .navigationTitle("RF recovery")
            .interactiveDismissDisabled(model.isRecoveryWorkflowBusy)
            .toolbar { Button("Close") { dismiss() }.disabled(model.isRecoveryWorkflowBusy) }
            .onChange(of: selected) { _, _ in stopped = false }
            .onChange(of: model.pendingRFRecoveries) { _, records in
                // A resolved-away record must not leave a stale selection.
                if let selected, !records.contains(where: { $0.id == selected }) {
                    self.selected = nil
                }
            }
        }
    }
}
