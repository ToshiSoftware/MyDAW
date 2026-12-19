// The MCP side of mydaw-mcp (docs/AI_CONTROL_PLAN_en.md §2, §8.1): an MCP
// server on stdin/stdout (newline-delimited JSON-RPC) that turns tool calls
// into MyDAW commands.
//
// Tools: MyDAW's "core" commands each as a tool of their own (fetched from
// MyDAW, so the relay knows nothing about the DAW), plus generic tools that
// reach every command. MyDAW is launched only when a tool is called, never
// when the client starts the server: AI clients start their MCP servers at
// every session, and MyDAW should not open just because one began.

import Darwin
import Foundation

final class MCPServer {
    /// MCP protocol versions this server speaks, newest first.
    private static let supportedVersions = ["2025-06-18", "2025-03-26", "2024-11-05"]

    private var connection: MyDAWConnection?
    /// Core commands as last fetched from MyDAW (empty until it answered).
    private var coreCommands: [[String: Any]] = []
    /// Whether the client was told the tool list changed since it last asked.
    private var listedWithCoreTools = false

    private static let instructions = """
    MyDAW is a digital audio workstation on this Mac. Call mydaw_describe once \
    before the first command: it explains track references, positions \
    ("bar:beat:tick", e.g. "9:1:0"), dB levels and the confirmation rule. \
    Read the project with project_get_state before changing it. Commands that \
    answer NEEDS_CONFIRMATION must be confirmed by the user before you send \
    them again with "confirm": true. mydaw_list_commands lists every command; \
    mydaw_run_command runs any of them.
    """

    func run() -> Int32 {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(STDIN_FILENO, &chunk, chunk.count)
            if count < 0 && errno == EINTR { continue }
            if count <= 0 { return 0 }
            buffer.append(chunk, count: count)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer.subdata(in: buffer.startIndex..<newline)
                buffer = buffer.subdata(in: buffer.index(after: newline)..<buffer.endIndex)
                guard !line.isEmpty else { continue }
                handle(line)
            }
        }
    }

    // MARK: Messages

    private func handle(_ line: Data) {
        guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else {
            send(["jsonrpc": "2.0", "id": NSNull(), "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        let id = message["id"]
        guard let method = message["method"] as? String else { return }  // a response to us: none expected
        let params = message["params"] as? [String: Any] ?? [:]

        // Notifications get no answer.
        guard let id, !(id is NSNull) else { return }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String ?? Self.supportedVersions[0]
            let version = Self.supportedVersions.contains(requested) ? requested : Self.supportedVersions[0]
            reply(id, [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": true]],
                "serverInfo": ["name": "mydaw", "title": "MyDAW", "version": "1"],
                "instructions": Self.instructions,
            ])
        case "ping":
            reply(id, [:])
        case "tools/list":
            reply(id, ["tools": toolList()])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            reply(id, callTool(name, arguments))
            notifyIfToolsChanged()
        default:
            send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    private func reply(_ id: Any, _ result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func send(_ message: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        data.append(0x0A)
        data.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let written = write(STDOUT_FILENO, raw.baseAddress! + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    return
                }
                offset += written
            }
        }
    }

    // MARK: Tools

    private static func toolName(forCommand command: String) -> String {
        command.replacingOccurrences(of: ".", with: "_")
    }

    private static let genericTools: [[String: Any]] = [
        [
            "name": "mydaw_describe",
            "description": "How to use MyDAW's commands: references, positions, units and the confirmation rule. Read once before the first command.",
            "inputSchema": ["type": "object", "properties": [String: Any]()],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "mydaw_list_commands",
            "description": "Lists every MyDAW command with its parameters (JSON Schema) and attributes. 'domain' limits it to one area, e.g. \"track\", \"clip\", \"midi\", \"plugin\".",
            "inputSchema": [
                "type": "object",
                "properties": ["domain": ["type": "string", "description": "Only this domain (the part before the dot)."]],
            ],
            "annotations": ["readOnlyHint": true],
        ],
        [
            "name": "mydaw_run_command",
            "description": "Runs any MyDAW command by name (see mydaw_list_commands) with its parameters.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "command": ["type": "string", "description": "Command name, e.g. \"transport.play\"."],
                    "params": ["type": "object", "description": "The command's parameters."],
                ],
                "required": ["command"],
            ],
        ],
    ]

    private func toolList() -> [[String: Any]] {
        // Ask MyDAW only if it already runs and listens; never launch it here.
        if coreCommands.isEmpty, let commands = try? fetchCoreCommands(launching: false) {
            coreCommands = commands
        }
        listedWithCoreTools = !coreCommands.isEmpty
        let core = coreCommands.compactMap { command -> [String: Any]? in
            guard let name = command["name"] as? String else { return nil }
            let attributes = command["attributes"] as? [String] ?? []
            var description = command["summary"] as? String ?? ""
            if attributes.contains("destructive") {
                description += " Destructive: ask the user, then send \"confirm\": true."
            }
            if attributes.contains("stoppedOnly") {
                description += " Only while stopped."
            }
            var tool: [String: Any] = [
                "name": Self.toolName(forCommand: name),
                "description": description,
                "inputSchema": command["params"] as? [String: Any] ?? ["type": "object"],
            ]
            let readsOnly = name.hasSuffix(".get") || name.contains(".get_") || name.contains(".list")
            if readsOnly && !attributes.contains("mutating") {
                tool["annotations"] = ["readOnlyHint": true]
            } else if attributes.contains("destructive") {
                tool["annotations"] = ["destructiveHint": true]
            }
            return tool
        }
        return Self.genericTools + core
    }

    /// After the first successful call, tell a client that listed tools
    /// while MyDAW was not running that the core tools are now there.
    private func notifyIfToolsChanged() {
        guard !listedWithCoreTools, connection != nil else { return }
        if let commands = try? fetchCoreCommands(launching: false), !commands.isEmpty {
            coreCommands = commands
            listedWithCoreTools = true
            send(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
        }
    }

    private func callTool(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        let method: String
        var params = arguments
        switch name {
        case "mydaw_describe":
            method = "system.describe"
            params = [:]
        case "mydaw_list_commands":
            method = "system.list_commands"
        case "mydaw_run_command":
            guard let command = arguments["command"] as? String, !command.isEmpty else {
                return toolError("mydaw_run_command needs \"command\" (a command name such as \"transport.play\").")
            }
            method = command
            params = arguments["params"] as? [String: Any] ?? [:]
        default:
            guard let command = coreCommands.first(where: { Self.toolName(forCommand: $0["name"] as? String ?? "") == name }),
                  let commandName = command["name"] as? String else {
                // A core tool of an older listing: its name maps back.
                guard name.contains("_") else { return toolError("Unknown tool \(name).") }
                let parts = name.split(separator: "_", maxSplits: 1).map(String.init)
                method = parts[0] + "." + parts[1]
                break
            }
            method = commandName
        }

        do {
            let response = try request(method, params)
            if let error = response["error"] as? [String: Any] {
                return toolError(Self.describe(error: error))
            }
            let result = response["result"] ?? NSNull()
            if method == "system.describe", let text = (result as? [String: Any])?["text"] as? String {
                return ["content": [["type": "text", "text": text]], "isError": false]
            }
            return ["content": [["type": "text", "text": Self.json(result)]], "isError": false]
        } catch {
            return toolError("\(error)")
        }
    }

    private func toolError(_ text: String) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": true]
    }

    /// The error for the AI to read: reason, message and hint.
    private static func describe(error: [String: Any]) -> String {
        let data = error["data"] as? [String: Any] ?? [:]
        var text = "\(data["reason"] as? String ?? "ERROR"): \(error["message"] as? String ?? "")"
        if let hint = data["hint"] as? String { text += "\nHint: \(hint)" }
        var extra = data
        extra.removeValue(forKey: "reason")
        extra.removeValue(forKey: "hint")
        if !extra.isEmpty { text += "\n" + json(extra) }
        return text
    }

    private static func json(_ value: Any) -> String {
        let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes, .fragmentsAllowed]
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: options) else { return "null" }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: MyDAW

    private func fetchCoreCommands(launching: Bool) throws -> [[String: Any]] {
        let response = try request("system.list_commands", [:], launching: launching)
        let commands = (response["result"] as? [String: Any])?["commands"] as? [[String: Any]] ?? []
        return commands.filter { ($0["attributes"] as? [String] ?? []).contains("core") }
    }

    /// Sends a command, reconnecting once if MyDAW was restarted, and
    /// launching MyDAW if it does not run.
    private func request(_ method: String, _ params: [String: Any], launching: Bool = true) throws -> [String: Any] {
        if let connection {
            if let response = try? connection.request(method, params) { return response }
            self.connection = nil
        }
        let connection = try connect(launching: launching)
        self.connection = connection
        return try connection.request(method, params)
    }

    private func connect(launching: Bool) throws -> MyDAWConnection {
        if let connection = try? MyDAWConnection() { return connection }
        guard launching else { throw RelayError.notRunning("MyDAW is not running.") }

        let wasRunning = Launcher.isMyDAWRunning()
        if !wasRunning {
            try Launcher.launchMyDAW()
        }
        // MyDAW opens its socket once its window is up.
        let deadline = Date().addingTimeInterval(wasRunning ? 2 : 30)
        while Date() < deadline {
            if let connection = try? MyDAWConnection() { return connection }
            usleep(250_000)
        }
        throw RelayError.notRunning(
            "DISABLED: MyDAW is running but does not accept commands. Ask the user to turn on Settings > External Control (AI) in MyDAW and press Apply."
        )
    }
}

/// Starting MyDAW: the app this relay is inside of.
enum Launcher {
    /// MyDAW.app around Contents/Helpers/mydaw-mcp.
    static var appBundleURL: URL? {
        let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
        let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        return bundle.pathExtension == "app" ? bundle : nil
    }

    static func isMyDAWRunning() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        process.arguments = ["-x", "MyDAW"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    static func launchMyDAW() throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        if let bundle = appBundleURL {
            process.arguments = [bundle.path]
        } else {
            process.arguments = ["-b", "com.tokada.MyDAW"]
        }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw RelayError.notRunning("Could not start MyDAW.")
        }
    }
}
