#if canImport(UIKit)
import UIKit
#endif

/// A short best-effort window for closing the current command stream. This does
/// not enable ongoing background RF operation and never substitutes for a deadline.
@MainActor
final class PM5BackgroundLease {
    #if canImport(UIKit)
    private var identifier: UIBackgroundTaskIdentifier = .invalid
    #endif

    func begin(expiration: @escaping @MainActor () -> Void) {
        end()
        #if canImport(UIKit)
        identifier = UIApplication.shared.beginBackgroundTask(withName: "Stop PM5 RF session") {
            Task { @MainActor in expiration() }
        }
        #endif
    }

    func end() {
        #if canImport(UIKit)
        guard identifier != .invalid else { return }
        let previous = identifier
        identifier = .invalid
        UIApplication.shared.endBackgroundTask(previous)
        #endif
    }
}
