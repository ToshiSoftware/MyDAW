import Foundation
import SwiftUI

/// External command control as a whole: the on/off setting, the server, the
/// commands, and what the transport bar's "AI" lamp shows
/// (docs/AI_CONTROL_PLAN_en.md §6.1).
@MainActor
public final class ControlCenter: ObservableObject {
    public static let shared = ControlCenter()

    private static let enabledKey = "MyDAW.externalControlEnabled"

    /// Off by default; MyDAW listens only while this is on.
    @Published public private(set) var isEnabled: Bool
    /// Why the server could not start, shown in the settings.
    @Published public private(set) var serverError: String?
    /// The lamp and the recent commands, in their own object so a command
    /// redraws only the lamp.
    public let activity = ControlActivity()

    let registry = CommandRegistry()
    private weak var state: ProjectState?
    private var server: ControlServer?

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.enabledKey)
        ControlCommands.registerAll(in: registry)
    }

    /// The relay inside this MyDAW.app (Contents/Helpers/mydaw-mcp).
    public static var relayURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/mydaw-mcp")
    }

    /// Registers the relay with Claude Code (for every project of the user).
    /// The `claude` command is given by its full path when found, since
    /// people who use Claude Code only in VS Code have none in the shell.
    public static var claudeCodeRegistrationCommand: String {
        let claude = ClaudeLocator.executablePath().map(shellQuoted) ?? "claude"
        return "\(claude) mcp add --scope user mydaw -- \(shellQuoted(relayURL.path))"
    }

    private static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Called once the project state exists (the main window appeared).
    public func attach(_ state: ProjectState) {
        self.state = state
        if isEnabled { startServer() }
    }

    public func setEnabled(_ enabled: Bool) {
        guard enabled != isEnabled else { return }
        isEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if enabled {
            startServer()
        } else {
            stopServer()
        }
        ControlLog.write(enabled ? "external control turned on" : "external control turned off")
    }

    /// Closes the socket (at quit).
    public func shutdown() {
        stopServer()
    }

    /// Retries while another MyDAW still holds the socket: a MyDAW that
    /// restarts itself (another sample rate) hands it over as it quits.
    private var startRetryCount = 0
    private static let startRetryLimit = 30

    private func startServer() {
        guard server == nil, state != nil, isEnabled else { return }
        let server = ControlServer { [weak self] line, reply in
            guard let self, let state = self.state else {
                reply(nil)
                return
            }
            self.registry.enqueue(line, state: state, log: { [weak self] method, ok, detail in
                self?.record(method: method, ok: ok, detail: detail)
            }, reply: reply)
        }
        do {
            try server.start()
            self.server = server
            serverError = nil
            startRetryCount = 0
            ControlLog.write("listening on \(ControlProtocol.socketURL.path)")
        } catch ControlServer.ServerError.alreadyRunning where startRetryCount < Self.startRetryLimit {
            startRetryCount += 1
            if startRetryCount == 1 { ControlLog.write("socket in use; waiting for the other MyDAW to let it go") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                MainActor.assumeIsolated { self?.startServer() }
            }
        } catch {
            startRetryCount = 0
            serverError = error.localizedDescription
            ControlLog.write("could not start: \(error.localizedDescription)")
        }
    }

    private func stopServer() {
        server?.stop()
        server = nil
        serverError = nil
    }

    private func record(method: String, ok: Bool, detail: String) {
        activity.record(ControlActivity.Entry(date: Date(), method: method, ok: ok, detail: detail))
        ControlLog.write("\(ok ? "ok  " : "FAIL") \(method) \(detail)")
    }
}

/// The lamp's state and the recent commands.
@MainActor
public final class ControlActivity: ObservableObject {
    public struct Entry: Identifiable {
        public let id = UUID()
        public let date: Date
        public let method: String
        public let ok: Bool
        public let detail: String
    }

    /// Lit for a moment after each command.
    @Published public private(set) var isLit = false
    @Published public private(set) var entries: [Entry] = []
    private var dimTask: Task<Void, Never>?

    func record(_ entry: Entry) {
        entries.append(entry)
        if entries.count > 100 { entries.removeFirst(entries.count - 100) }
        if !isLit { isLit = true }
        dimTask?.cancel()
        dimTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            self?.isLit = false
        }
    }
}

/// `~/Library/Logs/MyDAW/Control.log`: time, command, result. Past 1 MB the
/// older half is dropped.
enum ControlLog {
    private static let queue = DispatchQueue(label: "MyDAW.control.log")
    private static let maximumSize = 1_000_000

    static var url: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/MyDAW", isDirectory: true)
            .appendingPathComponent("Control.log")
    }

    static func write(_ message: String) {
        let line = "\(timestamp()) \(message)\n"
        queue.async {
            let url = Self.url
            let manager = FileManager.default
            try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !manager.fileExists(atPath: url.path) {
                manager.createFile(atPath: url.path, contents: nil)
            }
            guard let handle = try? FileHandle(forUpdating: url) else { return }
            defer { try? handle.close() }
            let size = (try? handle.seekToEnd()) ?? 0
            if size > UInt64(maximumSize) {
                try? handle.seek(toOffset: size / 2)
                var rest = (try? handle.readToEnd()) ?? Data()
                if let newline = rest.firstIndex(of: 0x0A) {
                    rest = rest.subdata(in: rest.index(after: newline)..<rest.endIndex)
                }
                try? handle.truncate(atOffset: 0)
                try? handle.write(contentsOf: rest)
            }
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    private static func timestamp() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter.string(from: Date())
    }
}
