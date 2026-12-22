import Darwin
import Foundation

struct UpdaterResult: Sendable {
    let stdout: Data
    let stderr: Data
    var output: String { String(decoding: stdout, as: UTF8.self) }
}

/// Lines the updater printed since the last call, in order.
public typealias UpdaterOutput = @Sendable ([String]) -> Void

/// Splits output into display lines. Progress meters redraw a line after a carriage return, so that ends one too.
struct LineSplitter {
    private var partial = Data()

    mutating func append(_ chunk: Data) -> [String] {
        partial.append(chunk)
        guard partial.count <= 16_384 else { return finish() }
        guard let end = partial.lastIndex(where: { $0 == 0x0A || $0 == 0x0D }) else { return [] }
        let complete = Data(partial[...end])
        partial = Data(partial[(end + 1)...])
        return Self.lines(complete)
    }

    mutating func finish() -> [String] {
        defer { partial = Data() }
        return Self.lines(partial)
    }

    private static func lines(_ data: Data) -> [String] {
        data.split(whereSeparator: { $0 == 0x0A || $0 == 0x0D }).map { String(decoding: $0, as: UTF8.self).displayText }
    }
}

enum UpdaterRunner {
    static func run(_ command: UpdaterCommand, in checkout: UpdaterCheckout, onOutput: UpdaterOutput? = nil,
                    verifyApproval: (@Sendable () throws -> Void)? = nil) async throws -> UpdaterResult {
        try await supervise(Supervisor(.updater(command, checkout), onOutput: onOutput, verifyApproval: verifyApproval))
    }

    fileprivate static func supervise(_ supervisor: Supervisor) async throws -> UpdaterResult {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { supervisor.start($0) }
        } onCancel: { supervisor.cancel() }
    }
}

enum ConsoleProcess {
    static func run(executable: URL, arguments: [String], directory: URL,
                    onOutput: @escaping UpdaterOutput) async throws {
        let job = ProcessJob.console(executable, arguments, directory)
        _ = try await UpdaterRunner.supervise(Supervisor(job, onOutput: onOutput))
    }
}

private enum ProcessJob {
    case updater(UpdaterCommand, UpdaterCheckout)
    case console(URL, [String], URL)

    var command: UpdaterCommand? {
        guard case .updater(let command, _) = self else { return nil }
        return command
    }

    func configure(_ process: Process, input: Pipe?) throws {
        // Set the group before entering checkout code. The console bootstrap execs the client in the same process.
        let group = """
            import os, sys
            if os.getpid() != os.getpgrp():
                os.setpgid(0, 0)
            sys.argv = sys.argv[1:]
            """
        var environment = ["PATH": "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
                           "HOME": NSHomeDirectory(), "TMPDIR": NSTemporaryDirectory(), "LC_ALL": "en_US.UTF-8",
                           "TERM": "dumb"]
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        switch self {
        case .updater(let command, let checkout):
            try checkout.assertUnchanged()
            let bootstrap = group + "\nimport runpy\nrunpy.run_path(sys.argv[0], run_name='__main__')"
            process.arguments = ["python3", "-ISBu", "-c", bootstrap, checkout.script.path] + command.arguments
            process.currentDirectoryURL = checkout.directory
            environment["GIT_TERMINAL_PROMPT"] = "0"
            environment["PM5_UPDATES_HOME"] = checkout.directory.path
            // A vanished subprocess must yield an EPIPE error rather than terminate the app.
            guard let input, fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
                throw DesktopError.updaterFailure("Could not configure the updater confirmation pipe.")
            }
            process.standardInput = input
        case .console(let executable, let arguments, let directory):
            let bootstrap = """
                \(group)
                import signal
                signal.signal(signal.SIGINT, signal.SIG_DFL)
                os.execv(sys.argv[0], sys.argv)
                """
            process.arguments = ["python3", "-ISBu", "-c", bootstrap, executable.path] + arguments
            process.currentDirectoryURL = directory
            environment["QT_QPA_PLATFORM"] = "offscreen"
            process.standardInput = FileHandle.nullDevice
        }
        process.environment = environment
    }
}

private final class Supervisor: @unchecked Sendable {

    private let queue = DispatchQueue(label: "org.pm5.desktop.process")
    private let job: ProcessJob
    private var command: UpdaterCommand? { job.command }
    private var name: String { command?.name ?? "The Proxmark client" }
    private var cancellation: Error {
        command.map { DesktopError.cancelled($0.name) as Error } ?? CancellationError()
    }
    private let onOutput: UpdaterOutput?
    private let verifyApproval: (@Sendable () throws -> Void)?
    private var outputLines = LineSplitter()
    private var errorLines = LineSplitter()
    private var continuation: CheckedContinuation<UpdaterResult, Error>?
    private let process = Process()
    private let input: Pipe?
    private let output = Pipe()
    private let errors = Pipe()
    private var sources: [DispatchSourceRead] = []
    private var deadline: DispatchSourceTimer?
    private var secondaryDeadline: DispatchSourceTimer?
    private var stdout = Data()
    private var stderr = Data()
    private var reportOutputExceeded = false
    private var openStreams = 2
    private var exitCode: Int32?
    private var failure: Error?
    private var suppliedConfirmation = false
    private var readBuffer = [UInt8](repeating: 0, count: 16_384)
    private let limit = 256 * 1024

    private var cancelRequested = false
    private var escalated = false

    init(_ job: ProcessJob, onOutput: UpdaterOutput?, verifyApproval: (@Sendable () throws -> Void)? = nil) {
        self.job = job
        input = job.command == nil ? nil : Pipe()
        self.onOutput = onOutput
        self.verifyApproval = verifyApproval
    }

    func start(_ continuation: CheckedContinuation<UpdaterResult, Error>) {
        queue.async {
            self.continuation = continuation
            if self.cancelRequested {
                self.finish(.failure(self.cancellation))
                return
            }
            self.launch()
        }
    }

    func cancel() {
        guard command?.isCancellable != false else { return }
        queue.async {
            self.cancelRequested = true
            self.stop(with: self.cancellation)
        }
    }

    private func launch() {
        do {
            try job.configure(process, input: input)
            process.standardOutput = output
            process.standardError = errors
            process.terminationHandler = { [weak self] process in
                let code = process.terminationStatus
                guard let self else { return }
                self.queue.async { self.didExit(code) }
            }
            try process.run()
            try? input?.fileHandleForReading.close()
            if command?.approval == nil { try? input?.fileHandleForWriting.close() }
            try? output.fileHandleForWriting.close()
            try? errors.fileHandleForWriting.close()
            watch(output.fileHandleForReading, isOutput: true)
            watch(errors.fileHandleForReading, isOutput: false)
            deadline = timer(after: command?.timeout ?? 30) { self.stop(with: DesktopError.timedOut(self.name)) }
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
                self.stop(with: DesktopError.updaterFailure("Could not read the process output."))
            }
        }
        source.resume()
    }

    private func receive(_ chunk: Data, isOutput: Bool) {
        guard failure == nil || command == nil else { return }
        if let onOutput {
            let lines = isOutput ? outputLines.append(chunk) : errorLines.append(chunk)
            if !lines.isEmpty { onOutput(lines) }
        }
        if let command { receiveUpdaterOutput(chunk, isOutput: isOutput, command: command) }
    }

    private func receiveUpdaterOutput(_ chunk: Data, isOutput: Bool, command: UpdaterCommand) {
        let count = isOutput ? stdout.count : stderr.count
        if count + chunk.count > limit {
            if command.isReadOnlyReport {
                // Keep early findings on stdout and the final diagnostic on stderr.
                // Continue draining so we can distinguish a failed report from an oversized successful one.
                reportOutputExceeded = true
                if isOutput {
                    if count < limit { stdout.append(chunk.prefix(limit - count)) }
                    return
                }
            } else if !command.keepsOutputTail || (command.approval != nil && !suppliedConfirmation) {
                stop(with: DesktopError.outputLimit)
                return
            }
        }
        if isOutput { append(chunk, to: &stdout, limit: limit) } else { append(chunk, to: &stderr, limit: limit) }
        guard isOutput, let input, let approval = command.approval, !suppliedConfirmation else { return }
        confirm(approval.response, header: approval.header, input: input)
    }

    private func confirm(_ response: Data, header: String, input: Pipe) {
        let prompt = Data("Type FLASH to proceed: ".utf8)
        guard let range = stdout.range(of: prompt) else { return }
        guard stdout[..<range.lowerBound].elementsEqual(header.utf8), range.upperBound == stdout.endIndex else {
            stop(with: DesktopError.stalePlan)
            return
        }
        do {
            try verifyApproval?()
            try input.fileHandleForWriting.write(contentsOf: response)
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
                self.stop(with: DesktopError.updaterFailure("\(self.name) left a child process running."))
            }
        }
        settle()
    }

    private func settle() {
        guard let exitCode, openStreams == 0 else { return }
        if let failure {
            if command == nil, escalated { finish(.failure(failure)) }
            return
        }
        if exitCode != 0 {
            let details = failureDetails()
            var summary = details.isEmpty ? "\(name) failed (exit \(exitCode))." : details
            if suppliedConfirmation {
                summary += "\nA firmware stage may already have run. "
                    + "Keep the PM5 powered and check USB before retrying."
            }
            finish(.failure(DesktopError.updaterFailure(summary)))
        } else if reportOutputExceeded {
            finish(.failure(DesktopError.outputLimit))
        } else if command?.approval != nil && !suppliedConfirmation {
            finish(.failure(DesktopError.stalePlan))
        } else {
            finish(.success(UpdaterResult(stdout: stdout, stderr: stderr)))
        }
    }

    private func failureDetails() -> String {
        func displayMessage(_ data: Data) -> String {
            String(decoding: data, as: UTF8.self).displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let excerptLimit = 2_000
        guard command?.isReadOnlyReport == true else {
            return String(displayMessage(stderr.isEmpty ? stdout : stderr).suffix(excerptLimit))
        }
        let output = displayMessage(stdout).utf8
        let errors = displayMessage(stderr).utf8
        let outputExcerpt = String(decoding: output.prefix(excerptLimit), as: UTF8.self)
            + (output.count > excerptLimit ? "…" : "")
        let errorExcerpt = (errors.count > excerptLimit ? "…" : "")
            + String(decoding: errors.suffix(excerptLimit), as: UTF8.self)
        if outputExcerpt.isEmpty { return errorExcerpt }
        if errorExcerpt.isEmpty { return outputExcerpt }
        return outputExcerpt + "\n\n" + errorExcerpt
    }

    private func stop(with error: Error) {
        guard failure == nil, continuation != nil else { return }
        failure = error
        let pid = process.processIdentifier
        signalGroup(pid, command == nil ? SIGINT : SIGTERM)
        secondaryDeadline?.cancel()
        secondaryDeadline = timer(after: command == nil ? 0.5 : 1) {
            self.signalGroup(pid, SIGKILL)
            if self.command == nil {
                self.escalated = true
                self.settle()
            } else if self.exitCode != nil {
                self.finish(.failure(error))
            } else {
                self.secondaryDeadline?.cancel()
                self.secondaryDeadline = self.timer(after: 1) { self.finish(.failure(error)) }
            }
        }
    }

    private func signalGroup(_ pid: Int32, _ signal: Int32) {
        guard pid > 0 else { return }
        if kill(-pid, signal) != 0, process.isRunning { _ = kill(pid, signal) }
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
        try? input?.fileHandleForWriting.close()
        if let onOutput {
            let lines = outputLines.finish() + errorLines.finish()
            if !lines.isEmpty { onOutput(lines) }
        }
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
