import Foundation
import Security
import os
import Synchronization

enum EngineFailure: Error, Equatable, LocalizedError {
    case notInstalled(String)
    case busy
    case couldNotStart
    case reported(String)
    /// macOS refused the engine access to its own files.
    case blocked(signatureIsValid: Bool)
    case stoppedUnexpectedly(String? = nil)

    var errorDescription: String? {
        switch self {
        case .notInstalled(let directory):
            "The analysis engine isn’t set up at \(directory). In Terminal, go to that folder and run “uv sync”, or choose the right folder in Settings > General."
        case .busy:
            "Another task is still running. Wait for it to finish or press Stop, then try again."
        case .couldNotStart:
            "The analysis engine couldn’t be opened. Check its folder in Settings > General, then try again."
        case .reported(let message):
            message
        case .blocked(signatureIsValid: false):
            "macOS blocked the analysis engine, because the certificate this app was built with is no longer valid. Quit the app, choose a valid certificate as described in the project’s Config/Signing.xcconfig, and build it again."
        case .blocked(signatureIsValid: true):
            "macOS didn’t let the analysis engine open its files. In System Settings > Privacy & Security > Files & Folders, allow Comfy Output Org to use the folder the engine is in. Then quit the app and open it again."
        case .stoppedUnexpectedly(let reason):
            "The analysis engine stopped before it finished. Finished work is kept. Run the health check in Settings, then try again.\(reason.map { "\n\n\($0)" } ?? "")"
        }
    }
}

/// Whether macOS still trusts the certificate an app was built with. It doesn't after Apple or Xcode revoked it.
enum AppSignature {
    static func isValid(_ app: URL = Bundle.main.bundleURL) -> Bool {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess, let code else { return false }
        return SecStaticCodeCheckValidity(code, [], nil) == errSecSuccess
    }
}

/// Runs the Python engine, one job at a time.
actor EngineClient {
    private var current: EngineRun?

    var isRunning: Bool { current != nil }

    /// The stream ends normally after a `result` or `cancelled` event, and throws `EngineFailure` otherwise.
    /// `input` is for keys. Its pipe stays open until the engine ends, so the engine notices when this app is gone.
    func run(_ arguments: [String], executable: URL,
             environment: [String: String] = ProcessInfo.processInfo.environment, input: Data? = nil)
        throws -> AsyncThrowingStream<EngineEvent, any Error> {
        guard current == nil else { throw EngineFailure.busy }
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            let directory = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            throw EngineFailure.notInstalled(directory.path)
        }
        let run = EngineRun(executable: executable, arguments: arguments, environment: environment, input: input)
        current = run
        let (stream, continuation) = AsyncThrowingStream.makeStream(of: EngineEvent.self)
        do {
            try run.start(continuation: continuation) { [weak self] in
                await self?.finished(run)
            }
        } catch {
            current = nil
            if EngineRun.isRefusal("\(error)") || (error as NSError).underlyingErrors.contains(where: { ($0 as NSError).code == Int(EPERM) }) {
                throw EngineFailure.blocked(signatureIsValid: AppSignature.isValid())
            }
            throw EngineFailure.couldNotStart
        }
        return stream
    }

    /// Asks the engine to stop. It finishes the current image first, so this can take a moment.
    func cancel() {
        current?.cancel()
    }

    /// Ends the engine at once. Finished work is already saved; only the current image is lost.
    func kill() {
        current?.kill()
    }

    /// For an engine that says nothing any more: asks it to stop, and returns what each of its threads was doing.
    func cancelWithReport() async -> String {
        guard let current else { return "" }
        return await current.cancelWithReport()
    }

    private func finished(_ run: EngineRun) {
        if current === run { current = nil }
    }
}

/// One engine process.
/// @unchecked Sendable: `process` is configured before launch and afterwards only signalled; everything mutable is in `state`.
final class EngineRun: @unchecked Sendable {
    private struct State {
        var continuation: AsyncThrowingStream<EngineEvent, any Error>.Continuation?
        var onFinish: (@Sendable () async -> Void)?
        var exitStatus: Int32?
        var outputEnded = false
        var errorsEnded = false
        /// The last lines the engine wrote for its log.
        var lastWords = ""
        var cancelRequested = false
        var sawResult = false
        var sawCancelled = false
        var errorMessage: String?
        var lastDone: Int?
    }

    private static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "imageorg", category: "engine")
    private let process = Process()
    private let output = Pipe()
    private let errors = Pipe()
    private let input: (pipe: Pipe, data: Data)?
    private let state = Mutex(State())

    init(executable: URL, arguments: [String], environment: [String: String], input: Data?) {
        self.input = input.map { (Pipe(), $0) }
        process.executableURL = executable
        process.arguments = arguments
        var env = environment
        env["PYTHONUNBUFFERED"] = "1"
        env["PYTHONIOENCODING"] = "utf-8"
        process.environment = env
        process.standardOutput = output
        process.standardError = errors
        process.standardInput = self.input?.pipe ?? FileHandle.nullDevice
    }

    func start(continuation: AsyncThrowingStream<EngineEvent, any Error>.Continuation,
               onFinish: @escaping @Sendable () async -> Void) throws {
        state.withLock {
            $0.continuation = continuation
            $0.onFinish = onFinish
        }
        process.terminationHandler = { [self] finished in
            let status = finished.terminationReason == .exit ? finished.terminationStatus : -1
            state.withLock { $0.exitStatus = status }
            finishIfDone()
            // A helper process could keep the pipe open after the engine exits. Don't wait for it forever.
            DispatchQueue.global().asyncAfter(deadline: .now() + 2) { [self] in
                state.withLock { $0.outputEnded = true; $0.errorsEnded = true }
                finishIfDone()
            }
        }
        do {
            try process.run()
        } catch {
            state.withLock { $0.continuation = nil; $0.onFinish = nil }
            throw error
        }

        if let input {
            let end = input.pipe.fileHandleForWriting
            _ = fcntl(end.fileDescriptor, F_SETNOSIGPIPE, 1)  // an engine that is already gone must not end the app
            try? end.write(contentsOf: input.data)
        }

        // Both pipes are drained on their own threads, so a chatty log can never block the engine.
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            var parser = JSONLParser()
            Self.drain(output) { chunk in parser.feed(chunk).forEach(self.deliver) }
            parser.finish().forEach(deliver)
            state.withLock { $0.outputEnded = true }
            finishIfDone()
        }
        DispatchQueue.global(qos: .utility).async { [self] in
            Self.drain(errors) { chunk in
                let text = String(decoding: chunk, as: UTF8.self)
                Self.log.debug("\(text, privacy: .private)")
                state.withLock { $0.lastWords = String(($0.lastWords + text).suffix(20_000)) }
            }
            state.withLock { $0.errorsEnded = true }
            finishIfDone()
        }
    }

    func cancel() {
        let shouldSignal = state.withLock { s in
            guard s.exitStatus == nil else { return false }
            s.cancelRequested = true
            return true
        }
        if shouldSignal { process.terminate() }  // SIGTERM
    }

    func cancelWithReport() async -> String {
        cancel()
        state.withLock { $0.lastWords = "" }
        if state.withLock({ $0.exitStatus == nil }) { Darwin.kill(process.processIdentifier, SIGUSR1) }  // the engine answers this even when it hangs
        try? await Task.sleep(for: .milliseconds(300))
        return Self.places(in: state.withLock { $0.lastWords })
    }

    /// "cli:163 threading:359" for each thread, innermost first. No file names but those of the engine's own code.
    static func places(in report: String) -> String {
        var seen: [String] = []
        for thread in report.split(separator: /\n\s*\n/) {
            let steps = thread.matches(of: /([A-Za-z_]+)\.py", line (\d+)/).prefix(4).map { "\($0.1):\($0.2)" }.joined(separator: " ")
            if !steps.isEmpty, !seen.contains(steps) { seen.append(steps) }
        }
        return seen.joined(separator: " | ")
    }

    func kill() {
        cancel()
        if state.withLock({ $0.exitStatus == nil }) { Darwin.kill(process.processIdentifier, SIGKILL) }
    }

    private static func drain(_ pipe: Pipe, _ body: (Data) -> Void) {
        let fd = pipe.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                body(Data(buffer[0..<count]))
            } else if count == 0 || errno != EINTR {
                return
            }
        }
    }

    private func deliver(_ event: EngineEvent) {
        state.withLock { s in
            switch event {
            case .result: s.sawResult = true
            case .cancelled: s.sawCancelled = true
            case .error(let message): s.errorMessage = message
            case .progress(let done, _, _, _): s.lastDone = done
            default: break
            }
            s.continuation?.yield(event)
        }
    }

    private func finishIfDone() {
        let closing: (State, AsyncThrowingStream<EngineEvent, any Error>.Continuation)? = state.withLock { s in
            guard s.exitStatus != nil, s.outputEnded, s.errorsEnded, let continuation = s.continuation else { return nil }
            let snapshot = s
            s.continuation = nil
            s.onFinish = nil
            return (snapshot, continuation)
        }
        guard let (s, continuation) = closing else { return }
        // Free the engine before ending the stream, so the caller can start the next job straight away.
        Task {
            await s.onFinish?()
            if let message = s.errorMessage {
                continuation.finish(throwing: EngineFailure.reported(message))
            } else if s.sawCancelled || (s.sawResult && s.exitStatus == 0) {
                continuation.finish()
            } else if s.cancelRequested {
                continuation.yield(.cancelled(done: s.lastDone))
                continuation.finish()
            } else if Self.isRefusal(s.lastWords) {
                continuation.finish(throwing: EngineFailure.blocked(signatureIsValid: AppSignature.isValid()))
            } else {
                let last = s.lastWords.split(whereSeparator: \.isNewline).last.map { String($0.prefix(300)) }
                let status = s.exitStatus == -1 ? "macOS or another program ended it." : "It ended with status \(s.exitStatus ?? 0)."
                continuation.finish(throwing: EngineFailure.stoppedUnexpectedly([status, last].compactMap { $0 }.joined(separator: " ")))
            }
        }
    }

    static func isRefusal(_ text: String) -> Bool { text.contains("Operation not permitted") }
}
