import SwiftUI

@MainActor
struct PM5PrivacySettingsView: View {
    @ObservedObject var model: PM5ViewModel

    var body: some View {
        let lock = model.appLock
        Toggle(isOn: Binding(get: { lock.isEnabled }, set: { enabled in
            Task { await lock.setEnabled(enabled) }
        })) {
            Label("Require Face ID or passcode", systemImage: "lock.shield")
        }
        .accessibilityIdentifier("privacy.enabled")
        .disabled(lock.isAuthenticating || model.isBusy || model.isLifecycleTransitioning)
        Text("Protect all tabs on launch and after leaving the app. iOS uses available biometrics or your device passcode. Files you export are separate.")
            .font(.caption).foregroundStyle(.secondary)
        if let message = lock.message { Text(message).font(.callout).foregroundStyle(.orange) }
        if lock.isEnabled {
            Button("Lock now", systemImage: "lock.fill") {
                model.cancelAutomaticReconnect()
                lock.lock()
            }
            .disabled(lock.isAuthenticating || model.isBusy || model.isVaultBusy || model.isLifecycleTransitioning || model.isConnecting)
        }
    }
}

@MainActor
struct PM5LockedView: View {
    @ObservedObject var model: PM5ViewModel

    var body: some View {
        let lock = model.appLock
        VStack(spacing: 18) {
            Image(systemName: "lock.shield.fill").font(.largeTitle).foregroundStyle(.mint)
            Text("PM5 Companion is locked").font(.title2.bold()).multilineTextAlignment(.center)
            Button("Unlock", systemImage: "faceid") { Task { await lock.unlock() } }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(lock.isAuthenticating)
                .accessibilityIdentifier("privacy.unlock")
            if let message = lock.message { Text(message).font(.callout).multilineTextAlignment(.center) }
            if model.sessionStatus.stop == .available {
                Button("Stop RF activity", role: .destructive) { model.stopLongOperation() }
                    .buttonStyle(.bordered).controlSize(.large)
            }
            if model.rfShutdownUnconfirmed {
                Text("RF shutdown unconfirmed. Use the PM5’s physical stop or power controls if needed.")
                    .font(.callout).foregroundStyle(.orange)
            }
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(uiColor: .systemBackground))
    }
}

/// A window-level cover also hides sheets and file previews in the app switcher.
/// Do not destroy a system authentication prompt when it makes the scene inactive.
struct PM5PrivacyCover: UIViewRepresentable {
    let obscured: Bool

    final class Anchor: UIView {
        private let cover = UIView()
        var obscured = false { didSet { refresh() } }
        override func didMoveToWindow() { super.didMoveToWindow(); refresh() }

        private func refresh() {
            guard obscured, let window else { cover.removeFromSuperview(); return }
            cover.backgroundColor = .systemBackground
            cover.frame = window.bounds
            cover.autoresizingMask = [.flexibleHeight, .flexibleWidth]
            window.addSubview(cover)
        }
    }

    func makeUIView(context: Context) -> Anchor { Anchor() }
    func updateUIView(_ view: Anchor, context: Context) { view.obscured = obscured }
    static func dismantleUIView(_ view: Anchor, coordinator: ()) { view.obscured = false }
}
