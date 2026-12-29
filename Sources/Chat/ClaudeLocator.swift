import Foundation

/// Finds the Claude Code CLI the user installed (MyDAW does not ship it).
/// Used by the chat and by the settings' registration command.
enum ClaudeLocator {
    /// The Claude Code CLI: in the shell's usual places, else the newest copy
    /// inside a VS Code or Cursor extension.
    static func executablePath() -> String? {
        let manager = FileManager.default
        let home = manager.homeDirectoryForCurrentUser.path
        let fixed = [
            "\(home)/.local/bin/claude",
            "\(home)/.claude/local/claude",
            "/opt/homebrew/bin/claude",
            "/usr/local/bin/claude",
        ]
        if let found = fixed.first(where: { manager.isExecutableFile(atPath: $0) }) {
            return found
        }
        var candidates: [(version: [Int], path: String)] = []
        for folder in ["\(home)/.vscode/extensions", "\(home)/.vscode-insiders/extensions", "\(home)/.cursor/extensions"] {
            guard let names = try? manager.contentsOfDirectory(atPath: folder) else { continue }
            for name in names where name.hasPrefix("anthropic.claude-code-") {
                let path = "\(folder)/\(name)/resources/native-binary/claude"
                guard manager.isExecutableFile(atPath: path) else { continue }
                // anthropic.claude-code-2.1.352-darwin-arm64 → [2, 1, 352]
                let versionText = name.dropFirst("anthropic.claude-code-".count)
                    .split(separator: "-").first ?? ""
                let version = versionText.split(separator: ".").map { Int($0) ?? 0 }
                candidates.append((version, path))
            }
        }
        return candidates.max { $0.version.lexicographicallyPrecedes($1.version) }?.path
    }

    /// The environment of the user's login shell, as a terminal has it. An
    /// app started from the Finder gets a bare PATH, so tools Claude runs
    /// (git, python, brew…) would not be found. Read once, like VS Code does;
    /// falls back to this process's environment with the usual folders.
    static let shellEnvironment: [String: String] = {
        var fallback = ProcessInfo.processInfo.environment
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let extra = ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"]
        let path = (fallback["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin")
        fallback["PATH"] = (extra + [path]).joined(separator: ":")

        let shell = fallback["SHELL"] ?? "/bin/zsh"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: shell)
        let marker = "__MYDAW_ENV_START__"
        process.arguments = ["-l", "-i", "-c", "printf '\(marker)'; /usr/bin/env -0"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do { try process.run() } catch { return fallback }

        // A shell profile that waits for input must not hold MyDAW up.
        let deadline = DispatchTime.now() + .seconds(5)
        let finished = DispatchSemaphore(value: 0)
        var data = Data()
        DispatchQueue.global().async {
            data = output.fileHandleForReading.readDataToEndOfFile()
            finished.signal()
        }
        if finished.wait(timeout: deadline) == .timedOut {
            // An interactive shell ignores the polite request.
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            return fallback
        }
        guard let start = data.range(of: Data(marker.utf8)) else { return fallback }
        var environment: [String: String] = [:]
        for entry in data[start.upperBound...].split(separator: 0) {
            guard let text = String(data: Data(entry), encoding: .utf8),
                  let equals = text.firstIndex(of: "=") else { continue }
            environment[String(text[..<equals])] = String(text[text.index(after: equals)...])
        }
        guard environment["PATH"] != nil else { return fallback }
        // Shell-session variables that make no sense for a child process.
        for key in ["SHLVL", "_", "OLDPWD", "PWD", "TERM_SESSION_ID"] {
            environment.removeValue(forKey: key)
        }
        return environment
    }()
}
