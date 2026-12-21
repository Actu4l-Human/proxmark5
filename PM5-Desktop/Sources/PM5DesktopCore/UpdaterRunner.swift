import Darwin
import Foundation

struct UpdaterResult: Sendable {
    let stdout: Data
    let stderr: Data
    var output: String { String(decoding: stdout, as: UTF8.self) }
}

enum UpdaterRunner {
    static func run(_ command: UpdaterCommand, in checkout: UpdaterCheckout,
                    verifyApproval: (@Sendable () throws -> Void)? = nil) async throws -> UpdaterResult {
        try await withCheckedThrowingContinuation { continuation in
            let supervisor = Supervisor(command, checkout: checkout, verifyApproval: verifyApproval, continuation: continuation)
            supervisor.start()
        }
    }
}

private final class Supervisor: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.pm5.desktop.updater")
    private let command: UpdaterCommand
    private let checkout: UpdaterCheckout
    private let verifyApproval: (@Sendable () throws -> Void)?
    private var continuation: CheckedContinuation<UpdaterResult, Error>?
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let errors = Pipe()
    private var sources: [DispatchSourceRead] = []
    private var deadline: DispatchSourceTimer?
    private var secondaryDeadline: DispatchSourceTimer?
    private var stdout = Data()
    private var stderr = Data()
    private var openStreams = 2
    private var exitCode: Int32?
    private var failure: Error?
    private var suppliedConfirmation = false
    private var readBuffer = [UInt8](repeating: 0, count: 16_384)
    private let limit = 256 * 1024

    init(_ command: UpdaterCommand, checkout: UpdaterCheckout, verifyApproval: (@Sendable () throws -> Void)?,
         continuation: CheckedContinuation<UpdaterResult, Error>) {
        self.command = command
        self.checkout = checkout
        self.verifyApproval = verifyApproval
        self.continuation = continuation
    }

    func start() { queue.async { self.launch() } }

    private func launch() {
        do {
            try checkout.assertUnchanged()
            // Give Python and its git/make/Proxmark children a private group before
            // executing checkout code. No shell is involved in launching or cleanup.
            let bootstrap = """
                import os, runpy, sys
                if os.getpid() != os.getpgrp():
                    os.setpgid(0, 0)
                sys.argv = sys.argv[1:]
                runpy.run_path(sys.argv[0], run_name='__main__')
                """
            process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
            process.arguments = ["python3", "-ISBu", "-c", bootstrap, checkout.script.path] + command.arguments
            process.currentDirectoryURL = checkout.directory
            process.environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                                   "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LC_ALL": "en_US.UTF-8",
                                   "TERM": "dumb", "GIT_TERMINAL_PROMPT": "0", "PM5_UPDATES_HOME": checkout.directory.path]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            process.terminationHandler = { [weak self] process in
                let code = process.terminationStatus
                guard let self else { return }
                self.queue.async { self.didExit(code) }
            }
            // A vanished subprocess must yield an EPIPE error rather than terminate the app.
            guard fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw DesktopError.updaterFailure("Could not configure the updater confirmation pipe.")
            }
            try process.run()
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            if command.approval == nil { try? input.fileHandleForWriting.close() }
            watch(output.fileHandleForReading, isOutput: true)
            watch(errors.fileHandleForReading, isOutput: false)
            deadline = timer(after: command.timeout) { self.stop(with: DesktopError.timedOut(self.command.name)) }
        } catch {
            finish(.failure(error))
        }
    }

    private func watch(_ handle: FileHandle, isOutput: Bool) {
        let source = DispatchSource.makeReadSource(fileDescriptor: handle.fileDescriptor, queue: queue)
        sources.append(source)
        source.setCancelHandler { try? handle.close() }
        source.setEventHandler { [weak self] in
            guard let self else { return }
            let length = self.readBuffer.withUnsafeMutableBytes { bytes in
                Darwin.read(handle.fileDescriptor, bytes.baseAddress, bytes.count)
            }
            if length > 0 {
                self.receive(Data(self.readBuffer.prefix(length)), isOutput: isOutput)
            } else if length == 0 {
                source.cancel()
                self.openStreams -= 1
                self.settle()
            } else if errno != EINTR && errno != EAGAIN {
                self.stop(with: DesktopError.updaterFailure("Could not read the updater’s output."))
            }
        }
        source.resume()
    }

    private func receive(_ chunk: Data, isOutput: Bool) {
        guard failure == nil else { return }
        let count = isOutput ? stdout.count : stderr.count
        let requiresCompleteOutput = !command.keepsOutputTail || (command.approval != nil && !suppliedConfirmation)
        if count + chunk.count > limit && requiresCompleteOutput {
            stop(with: DesktopError.outputLimit)
            return
        }
        if isOutput { append(chunk, to: &stdout, limit: limit) } else { append(chunk, to: &stderr, limit: limit) }
        guard isOutput, let approval = command.approval, !suppliedConfirmation else { return }
        let prompt = Data("Type FLASH to proceed: ".utf8)
        guard let range = stdout.range(of: prompt) else { return }
        guard stdout[..<range.lowerBound].elementsEqual(approval.header.utf8), range.upperBound == stdout.endIndex else {
            stop(with: DesktopError.stalePlan)
            return
        }
        do {
            try verifyApproval?()
            try input.fileHandleForWriting.write(contentsOf: approval.response)
            suppliedConfirmation = true
            try? input.fileHandleForWriting.close()
        } catch {
            stop(with: error)
        }
    }

    private func didExit(_ code: Int32) {
        exitCode = code
        if openStreams != 0 && failure == nil {
            secondaryDeadline = timer(after: 1) {
                self.stop(with: DesktopError.updaterFailure("The updater left a child process running."))
            }
        }
        settle()
    }

    private func settle() {
        guard failure == nil, let exitCode, openStreams == 0 else { return }
        if exitCode != 0 {
            let message = String(decoding: stderr.isEmpty ? stdout : stderr, as: UTF8.self).displayText
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let details = String(message.suffix(2_000))
            var summary = details.isEmpty ? "\(command.name) failed (exit \(exitCode))." : details
            if suppliedConfirmation {
                summary += "\nA firmware stage may already have run. Keep the PM5 powered and check USB before retrying."
            }
            finish(.failure(DesktopError.updaterFailure(summary)))
        } else if command.approval != nil && !suppliedConfirmation {
            finish(.failure(DesktopError.stalePlan))
        } else {
            finish(.success(UpdaterResult(stdout: stdout, stderr: stderr)))
        }
    }

    private func stop(with error: Error) {
        guard failure == nil, continuation != nil else { return }
        failure = error
        // Keep stdin open until termination so a refused prompt cannot see confirmation.
        let pid = process.processIdentifier
        if pid > 0 {
            _ = kill(-pid, SIGTERM)
            if process.isRunning { _ = kill(pid, SIGTERM) }
        }
        secondaryDeadline?.cancel()
        secondaryDeadline = timer(after: 1) {
            if pid > 0 {
                _ = kill(-pid, SIGKILL)
                if self.process.isRunning { _ = kill(pid, SIGKILL) }
            }
            if self.exitCode != nil {
                self.finish(.failure(error))
            } else {
                self.secondaryDeadline?.cancel()
                self.secondaryDeadline = self.timer(after: 1) { self.finish(.failure(error)) }
            }
        }
    }

    private func timer(after seconds: TimeInterval, action: @escaping () -> Void) -> DispatchSourceTimer {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds)
        timer.setEventHandler(handler: action)
        timer.resume()
        return timer
    }

    private func finish(_ result: Result<UpdaterResult, Error>) {
        deadline?.cancel()
        secondaryDeadline?.cancel()
        deadline = nil
        secondaryDeadline = nil
        sources.forEach { $0.cancel() }
        sources.removeAll()
        process.terminationHandler = nil
        try? input.fileHandleForWriting.close()
        let pending = continuation
        continuation = nil
        pending?.resume(with: result)
    }
}

private func append(_ chunk: Data, to buffer: inout Data, limit: Int) {
    let overflow = buffer.count + chunk.count - limit
    if overflow > 0 { buffer.removeFirst(overflow) }
    buffer.append(chunk)
}
