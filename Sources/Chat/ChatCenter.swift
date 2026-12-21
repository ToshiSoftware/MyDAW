import AppKit
import Foundation
import SwiftUI

/// One entry of the conversation as shown in the chat.
struct ChatItem: Identifiable {
    enum Kind {
        case user(String)
        case assistant(String)
        case thinking(String)
        case tool(ToolCall)
        case permission(PermissionRequest)
        case notice(String, isError: Bool)
    }

    struct ToolCall {
        let toolUseID: String
        let name: String
        let input: [String: Any]
        var result: String?
        var isError = false
    }

    struct PermissionRequest {
        enum State { case pending, allowed, allowedAlways, denied }
        let requestID: String
        let toolName: String
        let description: String
        let input: [String: Any]
        let suggestions: [Any]
        var state: State = .pending
    }

    let id = UUID()
    var kind: Kind
}

/// What the input field's focus means to the rest of MyDAW: while it has the
/// keyboard, Space must type a space, not start playback. Its own object so
/// that only the play button follows it.
@MainActor
final class ChatInputFocus: ObservableObject {
    @Published var isFocused = false
    /// The input text view (the one shown now).
    weak var textView: NSTextView?

    /// Gives the input the keyboard (a click anywhere in its box, or ⌘V
    /// while a message's text is selected). False if it is not on screen.
    @discardableResult
    func focusInput(in window: NSWindow? = nil) -> Bool {
        guard let textView, let inputWindow = textView.window, window == nil || window === inputWindow else { return false }
        return inputWindow.firstResponder === textView || inputWindow.makeFirstResponder(textView)
    }
}

/// The built-in chat (docs/AI_CHAT_PLAN_en.md): runs the user's Claude Code
/// CLI and keeps the conversation. Its own ObservableObject, so the chat
/// redraws without the arranger and mixer.
@MainActor
final class ChatCenter: ObservableObject {
    static let shared = ChatCenter()

    enum Availability {
        case unknown
        case ready
        /// No Claude Code found.
        case notInstalled
    }

    @Published var isVisible = false
    /// Overlay, side panel or floating window (header menu; remembered).
    @Published var layout: ChatLayout = ChatLayout(rawValue: UserDefaults.standard.string(forKey: ChatLayout.key) ?? "") ?? .overlay {
        didSet {
            UserDefaults.standard.set(layout.rawValue, forKey: ChatLayout.key)
            // The input field moves to another view or window; the old
            // one may never hear that it lost the keyboard.
            focus.isFocused = false
        }
    }
    @Published private(set) var items: [ChatItem] = []
    @Published private(set) var isResponding = false
    @Published private(set) var availability: Availability = .unknown
    @Published private(set) var model: String?
    /// "MyDAW tools: connected / failed …" from the CLI's start message.
    @Published private(set) var mydawToolsStatus: String?
    @Published private(set) var lastCostUSD: Double?
    @Published private(set) var totalCostUSD: Double = 0
    /// The plan's usage window closest to its limit, 0…1, and its name.
    @Published private(set) var usage: (fraction: Double, window: String)?
    @Published var draft = ""
    /// Past conversations, newest first (refreshed when the list opens).
    @Published private(set) var history: [ChatConversationSummary] = []
    /// The conversation on screen, as kept in ChatHistory.
    @Published private(set) var conversationID = UUID()

    let focus = ChatInputFocus()

    weak var projectState: ProjectState?
    private var process: ClaudeProcess?
    private var sessionID: String?
    private var sessionDirectory: URL?
    private var isStopping = false
    private var conversationCreated = Date()
    /// The folder this conversation's Claude session lives in (a session is
    /// resumed only from there).
    private var conversationDirectory: String?
    /// Streamed message IDs (their text came as deltas; the full message
    /// repeats it) and where each streamed block went.
    private var streamedMessageIDs = Set<String>()
    private var currentMessageID: String?
    private var streamedBlocks: [Int: UUID] = [:]

    private init() {}

    /// Settings: the chat runs MyDAW's tools without asking. Other tools
    /// (files, commands) still ask.
    static let autoAllowMyDAWKey = "MyDAW.chatAutoAllowMyDAW"

    static var autoAllowsMyDAW: Bool {
        UserDefaults.standard.bool(forKey: autoAllowMyDAWKey)
    }

    /// The setting changed: the CLI only reads it at start, so a running one
    /// is stopped and the next message resumes the conversation with it.
    func setAutoAllowMyDAW(_ allow: Bool) {
        guard allow != Self.autoAllowsMyDAW else { return }
        UserDefaults.standard.set(allow, forKey: Self.autoAllowMyDAWKey)
        if !isResponding, process != nil { stopProcess() }
        pendingRestart = isResponding
    }

    /// Settings: the chat also runs commands and edits files without asking.
    static let autoAllowAllKey = "MyDAW.chatAutoAllowAll"

    static var autoAllowsAll: Bool {
        UserDefaults.standard.bool(forKey: autoAllowAllKey)
    }

    func setAutoAllowAll(_ allow: Bool) {
        guard allow != Self.autoAllowsAll else { return }
        UserDefaults.standard.set(allow, forKey: Self.autoAllowAllKey)
        if !isResponding, process != nil { stopProcess() }
        pendingRestart = pendingRestart || isResponding
    }

    /// Tool rules passed as `--allowedTools`. Deny rules in the user's own
    /// Claude Code settings still win.
    static var allowedTools: [String] {
        var tools: [String] = []
        if autoAllowsMyDAW { tools.append("mcp__mydaw") }
        if autoAllowsAll {
            tools += ["Bash", "Read", "Edit", "Write", "MultiEdit", "NotebookEdit",
                      "Glob", "Grep", "LS", "WebFetch", "WebSearch", "TodoWrite"]
        }
        return tools
    }

    private var pendingRestart = false

    func attach(_ state: ProjectState) {
        projectState = state
        ChatWindowController.shared.start(chat: self)
    }

    func toggleVisible() {
        isVisible.toggle()
        if isVisible, availability == .unknown {
            availability = ClaudeLocator.executablePath() == nil ? .notInstalled : .ready
        }
    }

    func recheckInstallation() {
        availability = ClaudeLocator.executablePath() == nil ? .notInstalled : .ready
    }

    // MARK: Sending

    func sendDraft() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isResponding else { return }
        guard startProcessIfNeeded() else { return }
        draft = ""
        items.append(ChatItem(kind: .user(text)))
        isResponding = true
        process?.send([
            "type": "user",
            "message": ["role": "user", "content": text],
        ])
    }

    /// Stops the reply in progress (the send button's Stop).
    func interrupt() {
        guard isResponding, let process else { return }
        process.send([
            "type": "control_request",
            "request_id": UUID().uuidString,
            "request": ["subtype": "interrupt"],
        ])
        // Any question still open is answered no, or the turn would wait.
        for index in items.indices {
            if case .permission(var request) = items[index].kind, request.state == .pending {
                request.state = .denied
                items[index].kind = .permission(request)
                answer(request, allow: false, always: false)
            }
        }
    }

    /// Keeps the conversation in the history and starts with an empty one.
    func newConversation() {
        saveConversation()
        stopProcess()
        resetConversation()
    }

    private func resetConversation() {
        sessionID = nil
        conversationDirectory = nil
        conversationID = UUID()
        conversationCreated = Date()
        items.removeAll()
        lastCostUSD = nil
        totalCostUSD = 0
    }

    // MARK: History

    func refreshHistory() {
        history = ChatHistory.list()
    }

    /// Shows a past conversation; the next message continues it.
    func openConversation(_ id: UUID) {
        guard id != conversationID, !isResponding, let record = ChatHistory.load(id) else { return }
        saveConversation()
        stopProcess()
        resetConversation()
        conversationID = record.id
        conversationCreated = record.created
        sessionID = record.sessionID
        conversationDirectory = record.directory
        items = record.items
        refreshHistory()
    }

    func deleteConversation(_ id: UUID) {
        if id == conversationID {
            guard !isResponding else { return }
            stopProcess()
            resetConversation()
        }
        ChatHistory.delete(id)
        refreshHistory()
    }

    /// Writes the conversation on screen to the history (nothing until the
    /// user has said something).
    private func saveConversation() {
        guard let first = items.first(where: { if case .user = $0.kind { return true }; return false }),
              case .user(let text) = first.kind else { return }
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        ChatHistory.save(ChatConversationRecord(
            id: conversationID,
            title: line.count > 80 ? String(line.prefix(80)) + "…" : line,
            created: conversationCreated,
            updated: Date(),
            sessionID: sessionID,
            directory: conversationDirectory ?? workingDirectory.path,
            items: items
        ))
    }

    /// At MyDAW's quit.
    func shutdown() {
        saveConversation()
        isStopping = true
        process?.kill()
        process = nil
    }

    // MARK: Permissions

    func answer(_ requestID: String, allow: Bool, always: Bool = false) {
        guard let index = items.firstIndex(where: {
            if case .permission(let request) = $0.kind { return request.requestID == requestID }
            return false
        }), case .permission(var request) = items[index].kind, request.state == .pending else { return }
        request.state = allow ? (always ? .allowedAlways : .allowed) : .denied
        items[index].kind = .permission(request)
        answer(request, allow: allow, always: always)
    }

    private func answer(_ request: ChatItem.PermissionRequest, allow: Bool, always: Bool) {
        var response: [String: Any]
        if allow {
            response = ["behavior": "allow", "updatedInput": request.input]
            if always, !request.suggestions.isEmpty {
                response["updatedPermissions"] = request.suggestions
            }
        } else {
            response = ["behavior": "deny", "message": "The user declined this in MyDAW's chat."]
        }
        process?.send([
            "type": "control_response",
            "response": ["subtype": "success", "request_id": request.requestID, "response": response],
        ])
    }

    // MARK: The CLI process

    /// The folder Claude works in: the project's, else ~/Documents/MyDAW.
    private var workingDirectory: URL {
        if let folder = projectState?.projectFolderURL, projectState?.isProjectOpen == true {
            return folder
        }
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MyDAW", isDirectory: true)
        try? FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        return documents
    }

    private func startProcessIfNeeded() -> Bool {
        let directory = workingDirectory
        if let process, process.isRunning {
            guard sessionDirectory?.standardizedFileURL != directory.standardizedFileURL else { return true }
            // Another project: Claude would work in the old folder.
            stopProcess()
            sessionID = nil
            conversationDirectory = nil
            items.append(ChatItem(kind: .notice(
                String(localized: "The project changed, so a new conversation starts."),
                isError: false
            )))
        }
        if process == nil || process?.isRunning != true, sessionID != nil,
           let previous = conversationDirectory,
           URL(fileURLWithPath: previous).standardizedFileURL != directory.standardizedFileURL {
            // A past conversation from another project: Claude cannot pick
            // it up here, so it starts afresh below the old messages.
            sessionID = nil
            items.append(ChatItem(kind: .notice(
                String(localized: "This conversation was in another project, so Claude starts afresh from here."),
                isError: false
            )))
        }
        guard let executable = ClaudeLocator.executablePath() else {
            availability = .notInstalled
            return false
        }
        availability = .ready

        let process = ClaudeProcess(options: .init(
            executable: executable,
            workingDirectory: directory,
            mcpConfigPath: writeMCPConfig(),
            appendSystemPrompt: systemPrompt(),
            resumeSessionID: sessionID,
            permissionMode: nil,
            allowedTools: Self.allowedTools
        ))
        process.onMessages = { [weak self, weak process] messages in
            guard let self, let process, self.process === process else { return }
            for message in messages { self.handle(message) }
        }
        process.onExit = { [weak self, weak process] status, stderr in
            guard let self, let process, self.process === process else { return }
            self.processDidExit(status: status, stderr: stderr)
        }
        do {
            try process.start()
        } catch {
            items.append(ChatItem(kind: .notice(
                String(localized: "Could not start Claude Code: \(error.localizedDescription)"),
                isError: true
            )))
            return false
        }
        self.process = process
        sessionDirectory = directory
        conversationDirectory = directory.path
        isStopping = false
        // Makes this app the one that answers permission prompts.
        process.send([
            "type": "control_request",
            "request_id": "init-\(UUID().uuidString)",
            "request": ["subtype": "initialize"],
        ])
        return true
    }

    private func stopProcess() {
        isStopping = true
        process?.stop()
        process = nil
        isResponding = false
    }

    private func processDidExit(status: Int32, stderr: String) {
        process = nil
        let wasResponding = isResponding
        isResponding = false
        guard !isStopping else { return }
        if wasResponding || status != 0 {
            var text = String(localized: "Claude Code stopped (status \(Int(status))).")
            let detail = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !detail.isEmpty { text += "\n" + String(detail.suffix(600)) }
            items.append(ChatItem(kind: .notice(text, isError: true)))
        }
        saveConversation()
    }

    /// `--mcp-config`: this MyDAW's relay, so the chat reaches this MyDAW.
    private func writeMCPConfig() -> String? {
        let config: [String: Any] = [
            "mcpServers": [
                "mydaw": ["type": "stdio", "command": ControlCenter.relayURL.path, "args": [String]()],
            ],
        ]
        let url = ControlProtocol.socketURL.deletingLastPathComponent().appendingPathComponent("chat-mcp.json")
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .withoutEscapingSlashes]) else { return nil }
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return url.path
        } catch {
            return nil
        }
    }

    private func systemPrompt() -> String {
        var text = """
        You are running inside the chat panel built into MyDAW, a digital audio workstation on this Mac. \
        The user talks to you while working in MyDAW. Operate MyDAW through the "mydaw" MCP tools; \
        call mydaw_describe once before the first MyDAW command. Keep replies short: the panel is narrow.
        """
        if let state = projectState, state.isProjectOpen, let name = state.openProjectName {
            text += " The open project is \"\(name)\""
            if let path = state.currentProjectURL?.path { text += " (\(path))" }
            text += "; the working directory is its folder."
        } else {
            text += " No project is open in MyDAW."
        }
        return text
    }

    // MARK: Messages from the CLI

    private func handle(_ message: [String: Any]) {
        switch message["type"] as? String {
        case "system":
            if message["subtype"] as? String == "init" {
                sessionID = message["session_id"] as? String ?? sessionID
                model = message["model"] as? String
                if let servers = message["mcp_servers"] as? [[String: Any]],
                   let mydaw = servers.first(where: { $0["name"] as? String == "mydaw" }) {
                    mydawToolsStatus = mydaw["status"] as? String
                }
            }
        case "stream_event":
            if let event = message["event"] as? [String: Any] { handleStreamEvent(event) }
        case "assistant":
            if let body = message["message"] as? [String: Any] { handleAssistant(body) }
        case "user":
            if let body = message["message"] as? [String: Any] { handleToolResults(body) }
        case "control_request":
            handleControlRequest(message)
        case "result":
            isResponding = false
            if pendingRestart {
                pendingRestart = false
                DispatchQueue.main.async { [weak self] in
                    MainActor.assumeIsolated {
                        guard let self, !self.isResponding else { return }
                        self.stopProcess()
                    }
                }
            }
            currentMessageID = nil
            streamedBlocks.removeAll()
            sessionID = message["session_id"] as? String ?? sessionID
            if let cost = (message["total_cost_usd"] as? NSNumber)?.doubleValue {
                lastCostUSD = cost
                totalCostUSD += cost
            }
            if message["is_error"] as? Bool == true {
                let text = message["result"] as? String
                    ?? (message["errors"] as? [String])?.joined(separator: "\n")
                    ?? String(localized: "Claude Code reported an error.")
                items.append(ChatItem(kind: .notice(text, isError: true)))
            }
            saveConversation()
        case "rate_limit_event":
            if let info = message["rate_limit_info"] as? [String: Any],
               let utilization = (info["utilization"] as? NSNumber)?.doubleValue {
                let window = (info["rateLimitType"] as? String ?? "").replacingOccurrences(of: "_", with: "-")
                usage = (utilization, window)
            }
        default:
            break
        }
    }

    private func handleStreamEvent(_ event: [String: Any]) {
        switch event["type"] as? String {
        case "message_start":
            currentMessageID = (event["message"] as? [String: Any])?["id"] as? String
            if let id = currentMessageID { streamedMessageIDs.insert(id) }
            streamedBlocks.removeAll()
        case "content_block_start":
            guard let index = event["index"] as? Int,
                  let block = event["content_block"] as? [String: Any] else { return }
            switch block["type"] as? String {
            case "text":
                let item = ChatItem(kind: .assistant(block["text"] as? String ?? ""))
                items.append(item)
                streamedBlocks[index] = item.id
            case "thinking":
                let item = ChatItem(kind: .thinking(block["thinking"] as? String ?? ""))
                items.append(item)
                streamedBlocks[index] = item.id
            default:
                break
            }
        case "content_block_delta":
            guard let index = event["index"] as? Int,
                  let delta = event["delta"] as? [String: Any],
                  let itemID = streamedBlocks[index],
                  let position = items.firstIndex(where: { $0.id == itemID }) else { return }
            switch (items[position].kind, delta["type"] as? String) {
            case (.assistant(let text), "text_delta"):
                items[position].kind = .assistant(text + (delta["text"] as? String ?? ""))
            case (.thinking(let text), "thinking_delta"):
                items[position].kind = .thinking(text + (delta["thinking"] as? String ?? ""))
            default:
                break
            }
        default:
            break
        }
    }

    private func handleAssistant(_ body: [String: Any]) {
        let wasStreamed = (body["id"] as? String).map { streamedMessageIDs.contains($0) } ?? false
        for block in body["content"] as? [[String: Any]] ?? [] {
            switch block["type"] as? String {
            case "text" where !wasStreamed:
                items.append(ChatItem(kind: .assistant(block["text"] as? String ?? "")))
            case "tool_use":
                guard let id = block["id"] as? String else { continue }
                let exists = items.contains {
                    if case .tool(let call) = $0.kind { return call.toolUseID == id }
                    return false
                }
                guard !exists else { continue }
                items.append(ChatItem(kind: .tool(.init(
                    toolUseID: id,
                    name: block["name"] as? String ?? "tool",
                    input: block["input"] as? [String: Any] ?? [:]
                ))))
            default:
                break
            }
        }
        // Thinking blocks that stayed empty (only a signature is sent) are
        // noise. The full message comes after its blocks' deltas.
        items.removeAll {
            if case .thinking(let text) = $0.kind { return text.isEmpty }
            return false
        }
    }

    private func handleToolResults(_ body: [String: Any]) {
        guard let content = body["content"] as? [[String: Any]] else { return }
        for block in content where block["type"] as? String == "tool_result" {
            guard let id = block["tool_use_id"] as? String,
                  let index = items.firstIndex(where: {
                      if case .tool(let call) = $0.kind { return call.toolUseID == id }
                      return false
                  }),
                  case .tool(var call) = items[index].kind else { continue }
            call.result = Self.text(of: block["content"])
            call.isError = block["is_error"] as? Bool ?? false
            items[index].kind = .tool(call)
        }
    }

    private func handleControlRequest(_ message: [String: Any]) {
        guard let requestID = message["request_id"] as? String,
              let request = message["request"] as? [String: Any] else { return }
        guard request["subtype"] as? String == "can_use_tool" else {
            // Nothing else is asked of this host; answer so the CLI goes on.
            process?.send([
                "type": "control_response",
                "response": ["subtype": "error", "request_id": requestID, "error": "Not supported by MyDAW"],
            ])
            return
        }
        let toolName = request["display_name"] as? String ?? request["tool_name"] as? String ?? "tool"
        items.append(ChatItem(kind: .permission(.init(
            requestID: requestID,
            toolName: toolName,
            description: request["description"] as? String ?? "",
            input: request["input"] as? [String: Any] ?? [:],
            suggestions: request["permission_suggestions"] as? [Any] ?? []
        ))))
    }

    /// A tool result's text: a string, or text blocks.
    static func text(of content: Any?) -> String {
        if let string = content as? String { return string }
        if let blocks = content as? [[String: Any]] {
            return blocks.compactMap { block -> String? in
                if block["type"] as? String == "text" { return block["text"] as? String }
                if block["type"] as? String == "image" { return "[image]" }
                return nil
            }.joined(separator: "\n")
        }
        return ""
    }
}
