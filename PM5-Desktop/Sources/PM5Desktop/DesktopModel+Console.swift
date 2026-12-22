import Foundation
import Observation
import PM5DesktopCore

@MainActor @Observable final class DesktopConsoleState {
    private(set) var transcript = ClientConsole.Transcript()
    fileprivate(set) var running: ClientConsole.Preset?
    fileprivate(set) var buildProblem: ClientConsole.Error?
    fileprivate var checkedFolder: UpdaterCheckout?

    func append(_ lines: [String]) { transcript.append(lines) }
    func clear() { transcript.clear() }
}

extension DesktopModel {
    var consoleBuildProblem: ClientConsole.Error? {
        guard let checkout, !demo else { return nil }
        if !ClientConsole.hasBuild(in: checkout) { return .clientNotBuilt }
        return outcome?.kind == .failure && console.checkedFolder == checkout ? console.buildProblem : nil
    }

    var canRunConsole: Bool {
        activity == nil && (demo || (checkout != nil && ports.count == 1 && consoleBuildProblem == nil))
    }

    func runConsole(_ preset: ClientConsole.Preset) {
        guard canRunConsole else { return }
        console.append(["— \(preset.title) —"])
        if demo {
            console.append(preset.demoOutput)
            return
        }
        guard let target = ports.first else { return }
        console.running = preset
        run("Running \(preset.title)", failure: "Couldn’t run the Proxmark client", usesUSB: true) { [self] checkout in
            defer { console.running = nil }
            do {
                try Task.checkCancellation()
                guard USBWatcher.connectedPorts() == [target] else { throw DesktopError.unsafeTarget }
                let state = console
                try await ClientConsole.run(preset, port: target, in: checkout) { lines in
                    DispatchQueue.main.async { MainActor.assumeIsolated { state.append(lines) } }
                }
                return nil
            } catch is CancellationError {
                console.append(["Stopped."])
                await resetPM5AfterClient()
                return Outcome(kind: .cancelled, title: "Stopped",
                               detail: "The client was stopped before it could switch the PM5 off itself. The PM5 was reset to idle. "
                                   + "None of these commands writes to a tag.")
            } catch {
                // The client switches the antenna off itself when a command ends normally. After a failure or a
                // timeout it may not have, so put the PM5 back to idle before anything else uses it.
                await resetPM5AfterClient()
                if let error = error as? ClientConsole.Error {
                    console.checkedFolder = checkout
                    console.buildProblem = error
                }
                throw error
            }
        }
    }

    /// Opens the PM5 once more the way the Tags page does, which sends break-loop and field-off, then lets go.
    private func resetPM5AfterClient() async {
        guard USBWatcher.connectedPorts().count == 1, session.state == .disconnected else { return }
        await session.connect(over: USBSerialTransport(path: ports.first!.rawValue))
        await session.disconnect()
    }
}
