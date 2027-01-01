import Foundation

enum RemoteMode: String, Codable, Sendable, CaseIterable {
    case coding, office
    var title: String { self == .coding ? "编程" : "办公" }
    func command(_ suffix: String) -> String { rawValue + "." + suffix }
}

struct Workspace: Sendable, Identifiable, Equatable {
    let id: String
    let name: String
    let path: String
    /// Android `CodingWorkspace.lastSessionId`, used for "继续上次会话".
    let lastSessionID: String?
    init(_ value: JSONValue) throws {
        id = try value.requiredString("id")
        path = value["path"].stringValue ?? ""
        name = value["name"].nonemptyString ?? path.nilIfEmpty ?? id
        lastSessionID = value["lastSessionId"].nonBlankString
    }
}

struct Conversation: Sendable, Identifiable, Equatable {
    let id: String
    let workspaceID: String
    let title: String
    let subAgents: [Conversation]
    let branchKind: String?
    let subAgentName: String?
    let subAgentRole: String?
    let createdAt: String?
    let updatedAt: String?
    /// When the session was last updated (or created), by the host's clock.
    let lastActivity: Date?
    /// Hosts report the count separately; the nested list may be omitted or partial.
    let subAgentCount: Int
    /// Android `CodingSessionBranchKind.displayName()`: unknown kinds are shown as mainline.
    var branchName: String { ["fork": "分叉", "review": "审核"][branchKind?.lowercased() ?? ""] ?? "主线" }
    /// The branch as the session list names it: only forks and reviews, not the usual mainline.
    private var notableBranch: String? { ["fork", "review"].contains(branchKind?.lowercased()) ? branchName : nil }
    /// Android `CodingSession.metadataText()`: "3天前，分叉，2 个子代理"; empty when there is nothing to say.
    func metadata(now: Date = Date()) -> String {
        [Self.ageText(updatedAt ?? createdAt, now: now), notableBranch, subAgentCount > 0 ? "\(subAgentCount) 个子代理" : nil]
            .compactMap { $0 }.joined(separator: "，")
    }
    /// Android `CodingSession.subAgentDisplayText()`.
    var subAgentDisplayText: String {
        ([subAgentName, subAgentRole].compactMap { $0 } + [branchName + "：" + title]).joined(separator: "，")
    }
    var detail: String? { metadata().nilIfEmpty }
    init(_ value: JSONValue, depth: Int = 0) throws {
        guard depth < 8 else { throw TransportError.invalidResponse }
        id = try value.requiredString("id")
        workspaceID = value["workspaceId"].stringValue ?? ""
        title = value["title"].nonBlankString ?? id
        branchKind = value["branchKind"].nonBlankString
        subAgentName = value["subAgentName"].nonBlankString
        subAgentRole = value["subAgentRole"].nonBlankString
        createdAt = value["createdAt"].nonBlankString
        updatedAt = value["updatedAt"].nonBlankString
        lastActivity = Self.date(updatedAt ?? createdAt)
        subAgents = try (value["subAgents"].arrayValue ?? []).map { try Conversation($0, depth: depth + 1) }
        subAgentCount = max(Int(clamping: value["subAgentCount"].intValue ?? 0), subAgents.count)
    }
    /// "刚刚", "5分钟前", "2小时前" or "3天前"; nil for a missing or unreadable time. A host clock
    /// slightly ahead of the phone also reads "刚刚".
    static func ageText(_ raw: String?, now: Date) -> String? {
        guard let date = date(raw) else { return nil }
        let minutes = Int(now.timeIntervalSince(date) / 60)
        if minutes < 1 { return "刚刚" }
        if minutes < 60 { return "\(minutes)分钟前" }
        let hours = minutes / 60
        return hours >= 24 ? "\(hours / 24)天前" : "\(hours)小时前"
    }
    private static func date(_ raw: String?) -> Date? {
        guard let raw else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: raw) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: raw)
    }
}

struct ConversationMessage: Sendable, Identifiable, Equatable {
    let id: String
    let role: String
    let content: String
    let truncated: Bool
    let totalBytes: Int64
    let version: String?
    let turnID: String?
    let noticeKind: String?
    var endsTurn: Bool {
        guard role == "system", let kind = noticeKind, kind != "retrying", kind != "compacted" else { return false }
        return RemoteErrorText.turnText(kind) != nil
    }
    let canFork: Bool
    let canCopy: Bool
    let turnIndex: Int
    let trimTurnsAfterTurn: Int
    /// Android shows "查看完整消息" only for a host preview that names its full version.
    var hasHostFullContent: Bool { truncated && version != nil }
    var author: String {
        switch role {
        case "user": "我"
        case "assistant": "codex"
        case "tool": "工具"
        case "system": "系统"
        default: "未知"
        }
    }
    init(_ value: JSONValue) throws {
        id = try value.requiredString("id")
        role = value["role"].stringValue ?? "unknown"
        content = value["content"].stringValue ?? ""
        truncated = value["contentTruncated"].boolValue ?? false
        totalBytes = value["contentUtf8ByteCount"].intValue ?? Int64(content.utf8.count)
        guard totalBytes >= 0, content.utf8.count <= 11 * 1_024 * 1_024 else { throw TransportError.invalidResponse }
        version = value["contentVersion"].nonemptyString
        turnID = value["turnId"].nonBlankString
        noticeKind = value["noticeKind"].nonBlankString
        canFork = value["actions"]["forkFromTurn"].boolValue == true && turnID != nil
        canCopy = value["actions"]["copy"].boolValue ?? !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        turnIndex = Int(clamping: value["turnIndex"].intValue ?? 0)
        trimTurnsAfterTurn = Int(clamping: value["operationPreview"]["trimTurnsAfterTurn"].intValue ?? 0)
    }
}

struct MessagePage: Sendable {
    var messages: [ConversationMessage]
    let older: String?
    let newer: String?
    let hasOlder: Bool
    let hasNewer: Bool
    let tailConnected: Bool
    let revision: String?
    let generating: Bool?
    let anchorFound: Bool
    let legacy: Bool
    /// Android `CodingRemoteRepository.loadMessagePage`: the host value, otherwise the last
    /// assistant message only when this page reaches the tail.
    let latestAssistantMessageID: String?

    // A displayed mode change or context compaction can follow the turn's actual result.
    var terminalNotice: ConversationMessage? {
        guard let tail = messages.last(where: { $0.role != "system" || $0.turnID != nil || $0.noticeKind != nil }) else { return nil }
        if tail.endsTurn { return tail }
        guard tail.noticeKind == "compacted", let turn = tail.turnID,
              let result = messages.last(where: { $0.turnID == turn && $0.noticeKind != "compacted" }),
              result.endsTurn else { return nil }
        return result
    }

    /// A failure can precede any assistant reply, and its live event may be lost on disconnect.
    /// An idle snapshot of the preceding turn is not evidence that a queued send finished.
    func hasNewTerminalNotice(after position: HistoryPosition?, queued: Bool) -> Bool {
        guard tailConnected, generating == false, let position,
              let end = terminalNotice, let endIndex = messages.lastIndex(where: { $0.id == end.id }) else { return false }
        let start: Int
        if let previous = position.afterMessageId {
            guard let index = messages.firstIndex(where: { $0.id == previous }) else { return false }
            start = index + 1
        } else {
            guard !hasOlder else { return false }
            start = 0
        }
        guard start <= endIndex else { return false }
        return !queued || (end.turnID != nil && messages[start...endIndex].contains { $0.role == "user" && $0.turnID == end.turnID })
    }

    init(_ value: JSONValue, legacy: Bool = false) throws {
        guard let array = value["messages"].arrayValue else { throw TransportError.invalidResponse }
        messages = try array.map(ConversationMessage.init)
        guard Set(messages.map(\.id)).count == messages.count else { throw TransportError.invalidResponse }
        older = value["olderCursor"].nonemptyString ?? value["nextCursor"].nonemptyString
        newer = value["newerCursor"].nonemptyString
        hasOlder = value["hasOlder"].boolValue ?? false
        hasNewer = value["hasNewer"].boolValue ?? false
        tailConnected = value["tailConnected"].boolValue ?? !hasNewer
        revision = value["historyRevision"].nonemptyString
        generating = value["generating"].boolValue
        anchorFound = value["anchorFound"].boolValue ?? true
        self.legacy = legacy
        latestAssistantMessageID = value["latestAssistantMessageId"].nonBlankString
            ?? (tailConnected ? messages.last(where: { $0.role == "assistant" })?.id : nil)
        guard !hasOlder || older != nil, !hasNewer || newer != nil else { throw TransportError.invalidResponse }
    }
}

extension JSONValue {
    var nonemptyString: String? { stringValue?.nilIfEmpty }
    /// Android `optionalString`: absent, blank and the literal "null" are all missing.
    var nonBlankString: String? {
        guard let value = stringValue, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              value.lowercased() != "null" else { return nil }
        return value
    }
    func requiredString(_ key: String) throws -> String {
        guard let value = self[key].nonemptyString else { throw TransportError.invalidResponse }
        return value
    }
}
extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

actor ConversationRepository {
    let gateway: any RemoteGateway
    let mode: RemoteMode
    private var capabilities: Set<String>?
    private var legacy = false

    init(gateway: any RemoteGateway, mode: RemoteMode) { self.gateway = gateway; self.mode = mode }

    func call(_ suffix: String, payload: [String: JSONValue] = [:], expecting: String,
              requestID: String? = nil, operationID: String? = nil) async throws -> JSONValue {
        let command = RemoteCommand(type: mode.command(suffix), payload: .object(payload),
                                    requestID: requestID ?? "ios-request-" + UUID().uuidString.lowercased(), operationID: operationID)
        let event = try await gateway.request(command)
        if let code = event.errorCode { throw TransportError.remote(code) }
        guard event.eventType == mode.command(expecting) else { throw TransportError.invalidResponse }
        return event.payload
    }

    func workspaces() async throws -> [Workspace] {
        let result = try await call("workspaces.list", expecting: "workspaces.list.result")
        guard let array = result["workspaces"].arrayValue else { throw TransportError.invalidResponse }
        let values = try array.map(Workspace.init)
        guard Set(values.map(\.id)).count == values.count else { throw TransportError.invalidResponse }
        return values
    }
    func conversations(workspace: String) async throws -> [Conversation] {
        let result = try await call("sessions.list", payload: ["workspaceId": .string(workspace)], expecting: "sessions.list.result")
        guard let array = result["sessions"].arrayValue else { throw TransportError.invalidResponse }
        let values = try array.map { try Conversation($0) }
        guard Set(values.map(\.id)).count == values.count else { throw TransportError.invalidResponse }
        return values
    }
    func create(workspace: String, title: String) async throws -> Conversation {
        let result = try await call("session.create", payload: ["workspaceId": .string(workspace), "title": .string(title)], expecting: "session.created")
        return try Conversation(result["session"])
    }
    func sessionOperation(action: String, session: String, extra: [String: JSONValue] = [:]) async throws -> JSONValue {
        let thread = ["fork", "compact"].contains(action)
        guard ["rename", "archive", "delete"].contains(action) || (mode == .coding && thread) else {
            throw TransportError.remote("unsupported_command")
        }
        var payload = extra; payload["sessionId"] = .string(session)
        let result = try await call("session." + action, payload: payload,
                                    expecting: thread ? "session.thread.operation.result" : "session.operation.result")
        try validateOperation(result, targetKey: "sessionId", target: session, action: action,
                              successKey: thread ? "accepted" : action == "rename" ? "updated" : "removed")
        if action == "fork" { _ = try Conversation(result["createdSession"]) }
        return result
    }
    func workspaceOperation(action: String, workspace: String, deleteLocalHistory: Bool = false) async throws -> JSONValue {
        guard mode == .coding, ["archive", "delete"].contains(action) else { throw TransportError.remote("unsupported_command") }
        let result = try await call("workspace." + action, payload: ["workspaceId": .string(workspace), "deleteLocalHistory": .bool(action == "delete" && deleteLocalHistory)],
                                    expecting: "workspace.operation.result")
        try validateOperation(result, targetKey: "workspaceId", target: workspace, action: action, successKey: "removed")
        return result
    }
    struct SubAgentDeletion: Sendable {
        let removed: [String]
        let failures: [(id: String, title: String, reason: String)]
    }
    func deleteSubAgents(of parent: Conversation) async throws -> SubAgentDeletion {
        guard mode == .coding else { throw TransportError.remote("unsupported_command") }
        var seen = Set<String>()
        let targets = parent.subAgents.filter { seen.insert($0.id).inserted }
        guard !targets.contains(where: { $0.id == parent.id }) else { throw TransportError.invalidResponse }
        var removed: [String] = [], failures: [(id: String, title: String, reason: String)] = []
        for target in targets {
            do {
                _ = try await sessionOperation(action: "delete", session: target.id, extra: ["deleteLocalHistory": .bool(false)])
                removed.append(target.id)
            } catch {
                failures.append((target.id, target.title, error.localizedDescription))
            }
        }
        return SubAgentDeletion(removed: removed, failures: failures)
    }
    private func validateOperation(_ result: JSONValue, targetKey: String, target: String, action: String, successKey: String) throws {
        // Older hosts may omit identity metadata; supplied metadata must still match the command.
        for (key, expected) in [(targetKey, target), ("action", action)] where result[key] != .null {
            guard result[key].stringValue == expected else { throw TransportError.invalidResponse }
        }
        guard let succeeded = result[successKey].boolValue else { throw TransportError.invalidResponse }
        guard succeeded else { throw TransportError.remote("operation_not_completed") }
    }
    func probeCapabilities() async throws {
        if capabilities != nil || legacy { return }
        let response: RemoteEvent
        do { response = try await gateway.request(RemoteCommand(type: "host.capabilities.get")) }
        catch TransportError.remote("unsupported_command") { legacy = true; capabilities = []; return }
        if response.errorCode == "unsupported_command" { legacy = true; capabilities = []; return }
        if let code = response.errorCode { throw TransportError.remote(code) }
        guard response.eventType == "host.capabilities.result", let values = response.payload["capabilities"].arrayValue,
              values.allSatisfy({ $0.stringValue != nil }) else { throw TransportError.invalidResponse }
        capabilities = Set(values.compactMap(\.stringValue))
    }
    func activityResponse(session: String, id: String? = nil, cursor: String? = nil, statusOnly: Bool = false) async throws -> JSONValue {
        try await probeCapabilities()
        guard capabilities?.contains("conversation.activities.v1") == true else { throw TransportError.remote("unsupported_command") }
        let type = id == nil ? "session.activities.list" : "session.activity.read"
        var payload: [String: JSONValue] = ["sessionId": .string(session)]
        if let id { payload["activityId"] = .string(id) }
        if let cursor { payload["cursor"] = .string(cursor) }
        if statusOnly { payload["statusOnly"] = .bool(true) }
        let result = try await call(type, payload: payload, expecting: type + ".result")
        guard result["sessionId"].stringValue == session else { throw TransportError.invalidResponse }
        return result
    }

    func page(session: String, before: String? = nil, after: String? = nil, anchor: String? = nil) async throws -> MessagePage {
        try await probeCapabilities()
        let paged = capabilities?.contains("conversation.messages.pagination.v1") == true
        guard paged || (before == nil && after == nil) else { throw TransportError.remote("pagination_not_supported") }
        var payload: [String: JSONValue] = ["sessionId": .string(session), "limit": .int(100)]
        if paged {
            payload["pagingVersion"] = .int(1)
            if let before { payload["beforeCursor"] = .string(before) }
            if let after { payload["afterCursor"] = .string(after) }
            if let anchor { payload["anchorMessageId"] = .string(anchor) }
        }
        return try await MessagePage(call("messages.list", payload: payload, expecting: "messages.list.result"), legacy: !paged)
    }
    func content(session: String, message: ConversationMessage, cursor: String?) async throws -> JSONValue {
        try await probeCapabilities()
        guard capabilities?.contains("conversation.message.contentChunks.v1") == true else { throw TransportError.remote("content_not_supported") }
        return try await call("message.content.read", payload: ["sessionId": .string(session), "messageId": .string(message.id),
                 "contentVersion": message.version.map(JSONValue.string) ?? .null, "cursor": cursor.map(JSONValue.string) ?? .null], expecting: "message.content.result")
    }
    struct SendReceipt: Sendable, Equatable {
        /// "queue" when the host queued the turn behind a running one.
        let dispatchMode: String?
    }
    @discardableResult
    func send(session: String, text: String, items: [DraftInputItem], requestID: String, operationID: String) async throws -> SendReceipt {
        var payload: [String: JSONValue] = ["sessionId": .string(session)]
        if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { payload["text"] = .string(text) }
        if !items.isEmpty { payload["inputItems"] = .array(items.map { item in
            // Android `toInputItemsJson` also sends the name shown on the chip.
            .object(["type": .string(item.type), "name": item.name.map(JSONValue.string) ?? .null,
                     "displayName": .string(item.displayTitle), "path": .string(item.path)])
        }) }
        let response = try await call("message.send", payload: payload, expecting: "message.accepted", requestID: requestID, operationID: operationID)
        for (key, expected) in [("sessionId", session), ("operationId", operationID)] where response[key] != .null {
            guard response[key].stringValue == expected else { throw TransportError.invalidResponse }
        }
        guard let accepted = response["accepted"].boolValue else { throw TransportError.invalidResponse }
        guard accepted else { throw TransportError.remote("send_not_accepted") }
        return SendReceipt(dispatchMode: response["dispatchMode"].nonBlankString)
    }
    func stop(session: String) async throws -> String {
        let response = try await call("session.stop", payload: ["sessionId": .string(session)], expecting: "session.stop.result")
        guard response["stopped"].boolValue == true else { throw TransportError.remote("stop_not_accepted") }
        return response["statusText"].stringValue ?? "已停止；已经发生的文件修改不会被撤销。"
    }
}
