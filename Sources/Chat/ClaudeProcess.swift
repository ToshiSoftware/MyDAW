import Foundation

/// One run of the Claude Code CLI in headless stream-json mode
/// (docs/AI_CHAT_PLAN_en.md §3). Lines from its stdout are decoded off the
/// main thread and handed over in batches, so a fast stream of text does not
/// flood the main thread.
final class ClaudeProcess: @unchecked Sendable {
    struct Options {
        var executable: String
        var workingDirectory: URL
        var mcpConfigPath: String?
        var appendSystemPrompt: String?
        var resumeSessionID: String?
        var permissionMode: String?
        /// Permission rules allowed without asking (`--allowedTools`).
        var allowedTools: [String] = []
    }

    /// Decoded JSON objects, in order.
    var onMessages: (@MainActor ([[String: Any]]) -> Void)?
    /// The process ended: its exit status and the end of its stderr.
    var onExit: (@MainActor (Int32, String) -> Void)?

    private let process = Process()
    private let stdinPipe = Pipe()
    private let stdoutPipe = Pipe()
    private let stderrPipe = Pipe()
    private let writeQueue = DispatchQueue(label: "MyDAW.chat.stdin")
    private let lock = NSLock()
    private var lineBuffer = Data()
    private var pending: [[String: Any]] = []
    private var isDeliveryScheduled = false
    private var stderrTail = Data()

    init(options: Options) {
        process.executableURL = URL(fileURLWithPath: options.executable)
        var arguments = [
            "-p",
            "--input-format", "stream-json",
            "--output-format", "stream-json",
            "--verbose",
            "--include-partial-messages",
            "--permission-prompts", "host",
            "--permission-prompt-tool", "stdio",
        ]
        if let path = options.mcpConfigPath {
            arguments += ["--mcp-config", path]
        }
        if let prompt = options.appendSystemPrompt {
            arguments += ["--append-system-prompt", prompt]
        }
        if let session = options.resumeSessionID {
            arguments += ["--resume", session]
        }
        if let mode = options.permissionMode {
            arguments += ["--permission-mode", mode]
        }
        if !options.allowedTools.isEmpty {
            arguments += ["--allowedTools", options.allowedTools.joined(separator: ",")]
        }
        process.arguments = arguments
        process.currentDirectoryURL = options.workingDirectory
        var environment = ClaudeLocator.shellEnvironment
        // Tell tools and hooks who started them.
        environment["MYDAW_CHAT"] = "1"
        process.environment = environment
        process.standardInput = stdinPipe
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
    }

    var isRunning: Bool { process.isRunning }

    func start() throws {
        stdoutPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.consume(data)
        }
        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self else { return }
            if data.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.lock.lock()
            self.stderrTail.append(data)
            if self.stderrTail.count > 8192 {
                self.stderrTail = self.stderrTail.suffix(8192)
            }
            self.lock.unlock()
        }
        process.terminationHandler = { [weak self] process in
            guard let self else { return }
            // Let the last stdout lines arrive before reporting the end.
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) {
                self.lock.lock()
                let tail = String(decoding: self.stderrTail, as: UTF8.self)
                self.lock.unlock()
                let status = process.terminationStatus
                DispatchQueue.main.async {
                    onMainThread {
                        self.onExit?(status, tail)
                    }
                }
            }
        }
        // The CLI may end at any moment, also between the check in `send` and
        // the write: that write must fail, not end MyDAW with SIGPIPE.
        _ = fcntl(stdinPipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
    }

    /// Writes one JSON line to the CLI.
    func send(_ message: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(message),
              var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        let handle = stdinPipe.fileHandleForWriting
        writeQueue.async { [weak self] in
            guard let self, self.process.isRunning else { return }
            try? handle.write(contentsOf: data)
        }
    }

    /// Ends the CLI: closes its input (it finishes the turn and exits), then
    /// terminates it if it is still there.
    func stop() {
        writeQueue.async { [weak self] in
            guard let self else { return }
            try? self.stdinPipe.fileHandleForWriting.close()
        }
        let process = self.process
        DispatchQueue.global().asyncAfter(deadline: .now() + 1.5) {
            if process.isRunning { process.terminate() }
        }
    }

    /// For MyDAW's quit: no waiting.
    func kill() {
        if process.isRunning { process.terminate() }
    }

    // MARK: Reading

    private func consume(_ data: Data) {
        lock.lock()
        lineBuffer.append(data)
        var decoded: [[String: Any]] = []
        while let newline = lineBuffer.firstIndex(of: 0x0A) {
            let line = lineBuffer.subdata(in: lineBuffer.startIndex..<newline)
            lineBuffer = lineBuffer.subdata(in: lineBuffer.index(after: newline)..<lineBuffer.endIndex)
            // Unknown or broken lines are skipped: the format may change
            // between Claude Code versions.
            if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
                decoded.append(object)
            }
        }
        pending.append(contentsOf: decoded)
        let shouldSchedule = !pending.isEmpty && !isDeliveryScheduled
        if shouldSchedule { isDeliveryScheduled = true }
        lock.unlock()

        guard shouldSchedule else { return }
        // At most about 20 deliveries a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let batch = self.pending
            self.pending.removeAll()
            self.isDeliveryScheduled = false
            self.lock.unlock()
            onMainThread {
                self.onMessages?(batch)
            }
        }
    }
}
