import Foundation

/// Past conversations, kept so they can be read again and continued
/// (docs/AI_CHAT_PLAN_en.md §5.6). One JSON file per conversation in
/// ~/Library/Application Support/MyDAW/ChatHistory.
struct ChatConversationSummary: Identifiable {
    let id: UUID
    let title: String
    let updated: Date
    /// The folder Claude worked in (the project's folder).
    let directory: String
}

struct ChatConversationRecord {
    var id: UUID
    var title: String
    var created: Date
    var updated: Date
    var sessionID: String?
    var directory: String
    var items: [ChatItem]
}

enum ChatHistory {
    /// The oldest are removed past this many.
    static let limit = 200

    static var folderURL: URL {
        ControlProtocol.socketURL.deletingLastPathComponent().appendingPathComponent("ChatHistory", isDirectory: true)
    }

    private static func url(for id: UUID) -> URL {
        folderURL.appendingPathComponent(id.uuidString + ".json")
    }

    static func save(_ record: ChatConversationRecord) {
        let object: [String: Any] = [
            "version": 1,
            "id": record.id.uuidString,
            "title": record.title,
            "created": record.created.timeIntervalSince1970,
            "updated": record.updated.timeIntervalSince1970,
            "sessionID": record.sessionID ?? NSNull(),
            "directory": record.directory,
            "items": record.items.compactMap(encode),
        ]
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes]) else { return }
        try? FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        try? data.write(to: url(for: record.id), options: .atomic)
    }

    static func load(_ id: UUID) -> ChatConversationRecord? {
        guard let data = try? Data(contentsOf: url(for: id)),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return record(from: object, withItems: true)
    }

    static func delete(_ id: UUID) {
        try? FileManager.default.removeItem(at: url(for: id))
    }

    /// Newest first; trims the folder to `limit`.
    static func list() -> [ChatConversationSummary] {
        let files = (try? FileManager.default.contentsOfDirectory(at: folderURL, includingPropertiesForKeys: nil)) ?? []
        var summaries: [ChatConversationSummary] = []
        for file in files where file.pathExtension == "json" {
            guard let data = try? Data(contentsOf: file),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let record = record(from: object, withItems: false) else { continue }
            summaries.append(.init(id: record.id, title: record.title, updated: record.updated, directory: record.directory))
        }
        summaries.sort { $0.updated > $1.updated }
        if summaries.count > limit {
            for old in summaries[limit...] { delete(old.id) }
            summaries.removeLast(summaries.count - limit)
        }
        return summaries
    }

    private static func record(from object: [String: Any], withItems: Bool) -> ChatConversationRecord? {
        guard let idText = object["id"] as? String, let id = UUID(uuidString: idText) else { return nil }
        let items = withItems ? (object["items"] as? [[String: Any]] ?? []).compactMap(decode) : []
        return ChatConversationRecord(
            id: id,
            title: object["title"] as? String ?? "",
            created: Date(timeIntervalSince1970: (object["created"] as? NSNumber)?.doubleValue ?? 0),
            updated: Date(timeIntervalSince1970: (object["updated"] as? NSNumber)?.doubleValue ?? 0),
            sessionID: object["sessionID"] as? String,
            directory: object["directory"] as? String ?? "",
            items: items
        )
    }

    // MARK: Items

    private static func jsonSafe(_ value: Any) -> Any {
        JSONSerialization.isValidJSONObject(["v": value]) ? value : String(describing: value)
    }

    private static func encode(_ item: ChatItem) -> [String: Any]? {
        switch item.kind {
        case .user(let text):
            return ["type": "user", "text": text]
        case .assistant(let text):
            return ["type": "assistant", "text": text]
        case .thinking(let text):
            return ["type": "thinking", "text": text]
        case .tool(let call):
            return ["type": "tool", "id": call.toolUseID, "name": call.name,
                    "input": jsonSafe(call.input), "result": call.result ?? NSNull(), "isError": call.isError]
        case .permission(let request):
            let state: String
            switch request.state {
            case .pending, .denied: state = "denied"
            case .allowed: state = "allowed"
            case .allowedAlways: state = "allowedAlways"
            }
            return ["type": "permission", "tool": request.toolName, "description": request.description,
                    "input": jsonSafe(request.input), "state": state]
        case .notice(let text, let isError):
            return ["type": "notice", "text": text, "isError": isError]
        }
    }

    private static func decode(_ object: [String: Any]) -> ChatItem? {
        let text = object["text"] as? String ?? ""
        switch object["type"] as? String {
        case "user": return ChatItem(kind: .user(text))
        case "assistant": return ChatItem(kind: .assistant(text))
        case "thinking": return ChatItem(kind: .thinking(text))
        case "tool":
            return ChatItem(kind: .tool(.init(
                toolUseID: object["id"] as? String ?? UUID().uuidString,
                name: object["name"] as? String ?? "tool",
                input: object["input"] as? [String: Any] ?? [:],
                // An unfinished call shows as failed, not as still running.
                result: object["result"] as? String ?? "",
                isError: object["isError"] as? Bool ?? (object["result"] is NSNull)
            )))
        case "permission":
            let state: ChatItem.PermissionRequest.State
            switch object["state"] as? String {
            case "allowed": state = .allowed
            case "allowedAlways": state = .allowedAlways
            default: state = .denied
            }
            return ChatItem(kind: .permission(.init(
                requestID: "",
                toolName: object["tool"] as? String ?? "tool",
                description: object["description"] as? String ?? "",
                input: object["input"] as? [String: Any] ?? [:],
                suggestions: [],
                state: state
            )))
        case "notice": return ChatItem(kind: .notice(text, isError: object["isError"] as? Bool ?? false))
        default: return nil
        }
    }
}
