import AppKit
import Foundation

/// What a command needs and does (docs/AI_CONTROL_PLAN_en.md §5).
public struct ControlCommandAttributes: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    /// Changes the project (undoable; refused while the user drags).
    public static let mutating = ControlCommandAttributes(rawValue: 1 << 0)
    /// Needs `confirm: true` (see `ControlCommand.confirmation`).
    public static let destructive = ControlCommandAttributes(rawValue: 1 << 1)
    /// Only while the transport is stopped.
    public static let stoppedOnly = ControlCommandAttributes(rawValue: 1 << 2)
    /// May take seconds or more (the response waits for it).
    public static let longRunning = ControlCommandAttributes(rawValue: 1 << 3)
    /// Needs an open project.
    public static let needsProject = ControlCommandAttributes(rawValue: 1 << 4)
    /// Shown to AI clients as a tool of its own; the rest are reached
    /// through the generic run-command tool (docs/AI_CONTROL_PLAN_en.md §8.1).
    public static let core = ControlCommandAttributes(rawValue: 1 << 5)

    var names: [String] {
        var names: [String] = []
        if contains(.mutating) { names.append("mutating") }
        if contains(.destructive) { names.append("destructive") }
        if contains(.stoppedOnly) { names.append("stoppedOnly") }
        if contains(.longRunning) { names.append("longRunning") }
        if contains(.needsProject) { names.append("needsProject") }
        if contains(.core) { names.append("core") }
        return names
    }
}

/// What a command handler gets.
@MainActor
public struct ControlContext {
    public let state: ProjectState
    public let params: ControlParams
}

/// One command: its name, description, parameters (JSON Schema "properties")
/// and handler. The handler returns a JSON-compatible value.
@MainActor
public struct ControlCommand {
    public typealias Handler = @MainActor (ControlContext) async throws -> Any

    public let name: String
    public let summary: String
    /// JSON Schema properties of the parameters.
    public let properties: [String: Any]
    public let required: [String]
    public let attributes: ControlCommandAttributes
    /// For destructive commands: what would be lost, or nil when nothing
    /// would (e.g. a new project with nothing open). Without it a
    /// destructive command always needs `confirm`.
    public let confirmation: (@MainActor (ControlContext) -> String?)?
    public let handler: Handler

    public init(
        _ name: String,
        _ summary: String,
        properties: [String: Any] = [:],
        required: [String] = [],
        attributes: ControlCommandAttributes = [],
        confirmation: (@MainActor (ControlContext) -> String?)? = nil,
        handler: @escaping Handler
    ) {
        self.name = name
        self.summary = summary
        self.properties = properties
        self.required = required
        self.attributes = attributes
        self.confirmation = confirmation
        self.handler = handler
    }

    var schema: [String: Any] {
        var properties = self.properties
        if attributes.contains(.destructive) {
            properties["confirm"] = [
                "type": "boolean",
                "description": "Send true only after the user has agreed. Without it, a command that would lose something or cannot be taken back answers NEEDS_CONFIRMATION and says what.",
            ]
        }
        var schema: [String: Any] = ["type": "object", "properties": properties]
        if !required.isEmpty { schema["required"] = required }
        return schema
    }

    var listing: [String: Any] {
        [
            "name": name,
            "summary": summary,
            "params": schema,
            "attributes": attributes.names,
        ]
    }
}

/// JSON Schema fragments shared by the commands.
enum ControlSchema {
    static let position: [String: Any] = [
        "description": "Position: \"bar:beat:tick\" (bar and beat from 1, e.g. \"9:1:0\"), quarter-note beats from 0 (number), or {\"sec\": seconds}.",
        "anyOf": [["type": "string"], ["type": "number"], ["type": "object"]],
    ]
    static let track: [String: Any] = [
        "description": "Track: ID, number from the top (1-based), or exact name.",
        "anyOf": [["type": "string"], ["type": "integer"]],
    ]

    static func string(_ description: String, enum values: [String]? = nil) -> [String: Any] {
        var schema: [String: Any] = ["type": "string", "description": description]
        if let values { schema["enum"] = values }
        return schema
    }

    static func number(_ description: String) -> [String: Any] {
        ["type": "number", "description": description]
    }

    static func integer(_ description: String) -> [String: Any] {
        ["type": "integer", "description": description]
    }

    static func boolean(_ description: String) -> [String: Any] {
        ["type": "boolean", "description": description]
    }
}

/// All commands, and the one-at-a-time execution of requests.
@MainActor
public final class CommandRegistry {
    static let hungExportHint = "MyDAW needs to restart: its window asks the user whether to save the project first. project.save works as well. Should the plug-in respond again, the export ends."
    public private(set) var commands: [String: ControlCommand] = [:]
    public private(set) var order: [String] = []
    /// The request before this one, so requests run in arrival order even
    /// when a handler awaits.
    private var tail: Task<Void, Never>?

    public init() {}

    public func register(_ command: ControlCommand) {
        precondition(commands[command.name] == nil, "Duplicate control command \(command.name)")
        commands[command.name] = command
        order.append(command.name)
    }

    public func register(_ list: [ControlCommand]) {
        list.forEach(register)
    }

    /// Queues one decoded request; `reply` gets the response line (nil for a
    /// notification, which gets none). Call on the main thread, in arrival
    /// order.
    func enqueue(_ line: Data, state: ProjectState, log: @escaping @MainActor (String, Bool, String) -> Void, reply: @escaping @MainActor (Data?) -> Void) {
        let previous = tail
        let task = Task { @MainActor in
            _ = await previous?.value
            let response = await self.respond(to: line, state: state, log: log)
            reply(response.map(ControlJSON.encode))
        }
        tail = task
    }

    private func respond(to line: Data, state: ProjectState, log: @MainActor (String, Bool, String) -> Void) async -> [String: Any]? {
        guard let message = ControlJSON.decode(line) as? [String: Any] else {
            let error = ControlError(.parseError, "The request is not a JSON object.")
            log("(unparsed)", false, error.message)
            return ["jsonrpc": "2.0", "id": NSNull(), "error": error.json]
        }
        let id = message["id"]
        let isNotification = id == nil
        guard let method = message["method"] as? String else {
            let error = ControlError(.invalidParams, "The request has no \"method\".")
            log("(no method)", false, error.message)
            return ["jsonrpc": "2.0", "id": id ?? NSNull(), "error": error.json]
        }
        let params: [String: Any]
        switch message["params"] {
        case nil, is NSNull: params = [:]
        case let object as [String: Any]: params = object
        default:
            let error = ControlError(.invalidParams, "\"params\" must be an object.")
            log(method, false, error.message)
            return isNotification ? nil : ["jsonrpc": "2.0", "id": id!, "error": error.json]
        }

        do {
            let result = try await run(method, params: params, state: state)
            log(method, true, Self.summary(of: params))
            return isNotification ? nil : ["jsonrpc": "2.0", "id": id!, "result": result]
        } catch let error as ControlError {
            log(method, false, error.message)
            return isNotification ? nil : ["jsonrpc": "2.0", "id": id!, "error": error.json]
        } catch {
            let wrapped = ControlError(.internalError, error.localizedDescription)
            log(method, false, wrapped.message)
            return isNotification ? nil : ["jsonrpc": "2.0", "id": id!, "error": wrapped.json]
        }
    }

    /// Runs one command after checking its conditions. Also used by `batch`.
    func run(_ method: String, params values: [String: Any], state: ProjectState) async throws -> Any {
        guard let command = commands[method] else {
            throw ControlError(
                .methodNotFound,
                "Unknown command \"\(method)\".",
                hint: "system.list_commands lists every command."
            )
        }
        let params = ControlParams(values)
        for key in command.required where !params.has(key) {
            throw ControlError.missing(key)
        }
        let context = ControlContext(state: state, params: params)
        let engine = state.audioEngine

        // The edit that waits for it must not see the project change.
        if ClipStretcher.isRunning {
            throw ControlError(.busy, "MyDAW is converting recordings (tempo or pitch).", hint: "Wait a moment and try again.")
        }
        if command.attributes.contains(.needsProject), !state.isProjectOpen {
            throw ControlError(.noProject, "No project is open.", hint: "Open one with project.open or create one with project.new.")
        }
        if command.attributes.contains(.stoppedOnly) {
            if engine.isRecording || engine.isRecordPass {
                throw ControlError(.recording, "Not possible while recording.", hint: "Stop first (transport.stop).")
            }
            if engine.isPlaying {
                throw ControlError(.engineRunning, "Only possible while the transport is stopped.", hint: "Stop first (transport.stop).")
            }
        }
        if engine.isRenderHung,
           command.attributes.contains(.mutating) || method.hasPrefix("transport.") || method == "export.mix" {
            throw ControlError(.busy, "A plug-in does not respond, so the cancelled export cannot be ended.", hint: Self.hungExportHint)
        }
        if state.isExportingMasterMix,
           command.attributes.contains(.mutating) || method.hasPrefix("transport.") {
            throw ControlError(.busy, "MyDAW is exporting the mix.", hint: "Wait for export.status to report done, or export.cancel.")
        }
        if state.isOptimizingRecordings,
           command.attributes.contains(.mutating) || command.attributes.contains(.stoppedOnly) || method.hasPrefix("transport.") || method.hasPrefix("export.") {
            throw ControlError(.busy, "MyDAW is optimizing the recordings.", hint: "Wait until it is done and try again.")
        }
        if command.attributes.contains(.mutating), Self.isUserDragging(state) {
            throw ControlError(.busy, "The user is dragging in MyDAW.", hint: "Wait a moment and try again.")
        }
        if command.attributes.contains(.destructive), !params.isConfirmed {
            let loss = command.confirmation.map { $0(context) } ?? "This operation cannot be undone."
            if let loss {
                throw ControlError(
                    .needsConfirmation,
                    loss,
                    hint: "Ask the user, then call again with \"confirm\": true."
                )
            }
        }
        // An edit whose recordings could not be converted (tempo, pitch) is taken
        // back when it ends, unseen by the command: it must not report what
        // is gone.
        let takenBack = state.takenBackEditCount
        let result: Any
        do {
            result = try await command.handler(context)
        } catch {
            try Self.failIfTakenBack(state, since: takenBack)
            throw error
        }
        try Self.failIfTakenBack(state, since: takenBack)
        return result
    }

    static func failIfTakenBack(_ state: ProjectState, since count: Int) throws {
        guard state.takenBackEditCount != count else { return }
        throw ControlError(
            .internalError,
            "The recordings could not be converted to the tempo or pitch, or the user cancelled it, so the change was taken back.",
            hint: "Ask the user before trying again."
        )
    }

    /// Whether the user is in the middle of a drag (a clip, a marquee, a
    /// fader, a note...): a mouse button is down while MyDAW is active.
    static func isUserDragging(_ state: ProjectState) -> Bool {
        if state.clipDragPreview != nil || state.marqueeRect != nil { return true }
        return NSApp.isActive && NSEvent.pressedMouseButtons != 0
    }

    /// The parameters for the log, cut short.
    private static func summary(of params: [String: Any]) -> String {
        guard !params.isEmpty else { return "" }
        let text = String(decoding: ControlJSON.encode(params), as: UTF8.self)
        return text.count > 200 ? String(text.prefix(200)) + "…" : text
    }
}
