import Foundation
import LocalAuthentication
import Observation

/// Device authentication protects presentation. Disk protection and encrypted
/// exports have separate lifetimes and never use an app-stored passcode.
@MainActor
@Observable
final class PM5AppLock {
    private static let key = "PM5AppLockEnabled"
    private let defaults: UserDefaults
    private let evaluate: (LAContext, String) async throws -> Bool
    private var context: LAContext?
    @ObservationIgnored var onUnlock: (() -> Void)?
    private(set) var isEnabled: Bool
    private(set) var isLocked: Bool
    private(set) var message: String?
    var isAuthenticating: Bool { context != nil }

    init(defaults: UserDefaults, evaluate: @escaping (LAContext, String) async throws -> Bool = { context, reason in
        try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }) {
        self.defaults = defaults
        self.evaluate = evaluate
        let enabled = defaults.bool(forKey: Self.key)
        isEnabled = enabled
        isLocked = enabled
    }

    func lock() {
        context?.invalidate()
        context = nil
        message = nil
        isLocked = isEnabled
    }

    func unlock() async {
        guard isLocked, await authenticate("Unlock PM5 Companion and your local vault.") else { return }
        isLocked = false
        onUnlock?()
    }

    func setEnabled(_ enabled: Bool) async {
        guard !isLocked, enabled != isEnabled,
              await authenticate(enabled ? "Protect PM5 Companion on this device." : "Turn off PM5 Companion protection.") else { return }
        defaults.set(enabled, forKey: Self.key)
        isEnabled = enabled
    }

    private func authenticate(_ reason: String) async -> Bool {
        guard context == nil else { return false }
        let attempt = LAContext()
        context = attempt
        message = nil
        defer {
            if context === attempt { context = nil }
            attempt.invalidate()
        }
        do {
            let accepted = try await evaluate(attempt, reason)
            guard context === attempt, !Task.isCancelled else { return false }
            if !accepted { message = "Authentication was not completed. Try again." }
            return accepted
        } catch {
            if context === attempt { message = error.localizedDescription }
            return false
        }
    }
}
