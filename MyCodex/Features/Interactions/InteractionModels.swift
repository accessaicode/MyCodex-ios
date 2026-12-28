import Foundation

enum InteractionKind: String, Sendable, CaseIterable {
    case approval = "approval", plan = "plan.execution", tool = "tool.input", unsupported = "unsupported"
    var requestedEvent: String { rawValue + ".requested" }
    var completedEvent: String { rawValue + ".completed" }
    var title: String { switch self { case .approval: "审批请求"; case .plan: "计划已生成"; case .tool: "待回答问题"; case .unsupported: "主机交互（暂不支持）" } }
}

extension RemoteEvent {
    /// Android `interactionRequestId()`: a non-blank payload `requestId`, otherwise the envelope's.
    var interactionRequestID: String? {
        func nonBlank(_ value: String?) -> String? {
            guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return value
        }
        return nonBlank(payload["requestId"].stringValue) ?? nonBlank(requestId)
    }
}
struct InteractionKey: Hashable, Sendable {
    let kind: InteractionKind
    let requestID: String
    let namespace: String
    init(kind: InteractionKind, requestID: String, namespace: String? = nil) {
        self.kind = kind; self.requestID = requestID; self.namespace = namespace ?? kind.rawValue
    }
}
struct InteractionChoice: Equatable, Sendable { let id: String; let label: String; let enabled: Bool }
struct ToolInputOption: Equatable, Sendable { let value: String; let label: String; let detail: String? }
struct ToolInputQuestion: Equatable, Sendable {
    let id: String
    let header: String?
    let question: String
    let detail: String?
    let allowsOther: Bool
    let secret: Bool
    let options: [ToolInputOption]
}
struct PendingInteraction: Equatable, Sendable, Identifiable {
    let id: InteractionKey
    let eventType: String
    let sessionID: String?
    let threadID: String?
    let title: String
    let question: String
    let summary: String?
    let details: String?
    let choices: [InteractionChoice]
    let questions: [ToolInputQuestion]
    let asynchronous: Bool
    /// The summary to show between the question and the details: only for approvals and unsupported
    /// requests, and only when neither already shows it. Windows starts the details with the same
    /// summary, so a command would appear twice. It counts as shown only as whole lines of the
    /// details: a summary that is merely part of a longer line stays, so nothing is lost.
    var distinctSummary: String? {
        guard id.kind == .approval || id.kind == .unsupported else { return nil }
        let lines = Self.trimmedLines(summary ?? "")
        guard !lines.isEmpty, lines != Self.trimmedLines(question) else { return nil }
        let shown = Self.trimmedLines(details ?? "")
        if shown.count >= lines.count {
            for start in 0...(shown.count - lines.count) where Array(shown[start..<(start + lines.count)]) == lines { return nil }
        }
        return summary?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    /// The text's lines without surrounding blanks; a blank text has none.
    private static func trimmedLines(_ text: String) -> [String] {
        let text = text.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? [] : text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
    }
    /// Android `RemoteToolInputRequest.dismissActionLabel`.
    var cancelLabel: String { asynchronous ? "忽略" : "取消" }
    var textBytes: Int {
        [id.requestID, eventType, sessionID ?? "", threadID ?? "", title, question, summary ?? "", details ?? ""].reduce(0) { $0 + $1.utf8.count }
        + choices.reduce(0) { $0 + $1.id.utf8.count + $1.label.utf8.count }
        + questions.reduce(0) { total, q in total + q.id.utf8.count + (q.header?.utf8.count ?? 0) + q.question.utf8.count + (q.detail?.utf8.count ?? 0) + q.options.reduce(0) { $0 + $1.value.utf8.count + $1.label.utf8.count + ($1.detail?.utf8.count ?? 0) } }
    }
    /// Reads one host request. A malformed choice, question or option is skipped like Android;
    /// an entry that is unusable as a whole throws, and callers skip only that entry.
    static func parse(_ event: RemoteEvent) throws -> Self? {
        guard event.eventType.hasSuffix(".requested"), event.eventType.utf8.count <= 256 else { return nil }
        let kind = InteractionKind.allCases.first(where: { $0 != .unsupported && $0.requestedEvent == event.eventType }) ?? .unsupported
        let p = event.payload
        guard let requestID = event.interactionRequestID, requestID.utf8.count <= 1024 else { throw TransportError.invalidResponse }
        func text(_ key: String) -> String? { p[key].nonBlankString }
        func blank(_ value: String?) -> Bool { value?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false }
        var choices: [InteractionChoice] = [], questions: [ToolInputQuestion] = []
        let asynchronous = p["kind"].stringValue == "async"
        if kind == .approval || kind == .plan {
            let key = kind == .approval ? "decisions" : "actions"
            for value in (p[key].arrayValue ?? []).prefix(32) {
                guard let id = Self.choiceID(value["id"].stringValue, kind: kind), !choices.contains(where: { $0.id == id }) else { continue }
                let enabled = value["enabled"].boolValue ?? true
                let sessionAllowed = id != "allow_for_session" || p["canApproveForSession"].boolValue == true
                let label = value["label"].stringValue.flatMap { blank($0) ? nil : $0 } ?? Self.defaultChoiceLabels[id]!
                choices.append(InteractionChoice(id: id, label: label, enabled: enabled && sessionAllowed))
            }
            // Android supplies default choices only when the host omitted the list entirely;
            // a present but empty list means the host offers no choice.
            if choices.isEmpty, p.objectValue?[key] == nil {
                choices = kind == .approval
                    ? [InteractionChoice(id: "allow_once", label: "允许一次", enabled: true), InteractionChoice(id: "decline", label: "拒绝", enabled: true)]
                    : [InteractionChoice(id: "execute", label: "执行计划", enabled: true), InteractionChoice(id: "continue", label: "继续讨论", enabled: true)]
            }
        } else if kind == .tool {
            var ids = Set<String>()
            for value in (p["questions"].arrayValue ?? []).prefix(64) {
                guard value.objectValue != nil, let id = value["id"].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !id.isEmpty, id.utf8.count <= 1024, ids.insert(id).inserted else { continue }
                var values = Set<String>(), options: [ToolInputOption] = []
                for item in (value["options"].arrayValue ?? []).prefix(256) {
                    guard let option = Self.option(item), values.insert(option.value).inserted else { continue }
                    options.append(option)
                }
                let question = [value["question"].stringValue, value["header"].stringValue].compactMap { $0 }.first { !blank($0) } ?? "请输入"
                questions.append(ToolInputQuestion(id: id, header: value["header"].nonBlankString, question: question,
                    detail: value["description"].nonBlankString, allowsOther: value["isOther"].boolValue ?? false,
                    secret: value["isSecret"].boolValue ?? false, options: options))
            }
            // Android ignores a question request without any usable question.
            guard !questions.isEmpty else { throw TransportError.invalidResponse }
        }
        // Android title and question fallbacks per request type.
        let title: String, question: String
        switch kind {
        case .approval: title = text("title") ?? "审批请求"; question = text("questionText") ?? text("summaryText") ?? "允许此请求？"
        case .plan: title = text("title") ?? "计划已生成"; question = text("questionText") ?? "是否执行计划？"
        case .tool:
            title = text("title") ?? (asynchronous ? "待回答问题" : "计划模式")
            question = text("questionText") ?? text("headerText") ?? text("summaryText") ?? title
        case .unsupported: title = text("title") ?? kind.title; question = text("questionText") ?? text("headerText") ?? text("summaryText") ?? kind.title
        }
        let value = Self(id: InteractionKey(kind: kind, requestID: requestID, namespace: String(event.eventType.dropLast(".requested".count))), eventType: event.eventType, sessionID: text("sessionId"), threadID: text("threadId"),
                         title: title, question: question,
                         summary: text("summaryText"), details: kind == .plan ? text("planText") : text("detailsText"), choices: choices, questions: questions,
                         asynchronous: asynchronous)
        guard value.textBytes <= 2 * 1024 * 1024 else { throw TransportError.invalidResponse }
        return value
    }
    private static let defaultChoiceLabels = ["allow_once": "允许一次", "allow_for_session": "允许本会话", "decline": "拒绝",
                                              "execute": "执行计划", "continue": "继续讨论"]
    /// Android `toRemoteApprovalDecision` / `toRemotePlanExecutionAction`: ids are trimmed and
    /// case-insensitive, and approvals also accept `allowonce` / `allowforsession`.
    static func choiceID(_ raw: String?, kind: InteractionKind) -> String? {
        guard let raw else { return nil }
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch kind {
        case .approval: return ["allow_once": "allow_once", "allowonce": "allow_once", "allow_for_session": "allow_for_session",
                                "allowforsession": "allow_for_session", "decline": "decline"][id]
        case .plan: return ["execute", "continue"].contains(id) ? id : nil
        case .tool, .unsupported: return nil
        }
    }
    /// Android `toRemoteToolInputOptions`: an empty value falls back to the label and the other
    /// way round, both trimmed; an option with neither is skipped.
    static func option(_ item: JSONValue) -> ToolInputOption? {
        guard item.objectValue != nil else { return nil }
        func trimmed(_ key: String) -> String { item[key].stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }
        let rawValue = trimmed("value"), rawLabel = trimmed("label")
        let value = rawValue.isEmpty ? rawLabel : rawValue, label = rawLabel.isEmpty ? value : rawLabel
        guard !value.isEmpty, value.utf8.count <= 64 * 1024 else { return nil }
        return ToolInputOption(value: value, label: label, detail: item["description"].nonBlankString)
    }
    func command(choice: String) throws -> RemoteCommand {
        guard id.kind == .approval || id.kind == .plan, choices.contains(where: { $0.id == choice && $0.enabled }) else { throw InteractionError.invalidAnswer }
        var payload: [String: JSONValue] = ["requestId": .string(id.requestID), id.kind == .approval ? "decision" : "action": .string(choice)]
        if id.kind == .plan, let threadID { payload["threadId"] = .string(threadID) }
        return RemoteCommand(type: id.kind.rawValue + ".respond", payload: .object(payload))
    }
    func command(answers: [String: [String]]) throws -> RemoteCommand {
        guard id.kind == .tool, Set(answers.keys) == Set(questions.map(\.id)) else { throw InteractionError.invalidAnswer }
        var normalized: [String: JSONValue] = [:]
        for q in questions {
            // Current host question schema is single-choice; the wire uses arrays for all answers.
            guard let values = answers[q.id], values.count == 1, let answer = Self.normalizedAnswer(values[0], for: q) else { throw InteractionError.invalidAnswer }
            normalized[q.id] = .array([.string(answer)])
        }
        return RemoteCommand(type: "tool.input.respond", payload: .object(["requestId": .string(id.requestID), "answers": .object(normalized)]))
    }
    /// Android `normalizedAnswersFor`: answers are trimmed unless the question is secret, so a
    /// listed option is sent as its trimmed value; free text (no options, or "其他" when allowed)
    /// must not be empty.
    static func normalizedAnswer(_ raw: String, for question: ToolInputQuestion) -> String? {
        guard raw.utf8.count <= 64 * 1024 else { return nil }
        let value = question.secret ? raw : raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if question.options.contains(where: { $0.value == value }) { return value }
        guard question.options.isEmpty || question.allowsOther else { return nil }
        return value.isEmpty ? nil : value
    }
    func cancelCommand() throws -> RemoteCommand {
        guard id.kind == .tool else { throw InteractionError.invalidAnswer }
        return RemoteCommand(type: "tool.input.cancel", payload: .object(["requestId": .string(id.requestID)]))
    }
}

enum InteractionError: Error, LocalizedError { case invalidAnswer, staleSnapshot, unavailable, capacity
    var errorDescription: String? {
        switch self {
        case .invalidAnswer: "请完成所有输入。"
        case .staleSnapshot: "交互状态在加载期间发生变化，请刷新后继续。"
        case .unavailable: "该请求已处理或状态待核对，请先刷新。"
        case .capacity: "待处理请求超过本机安全容量，请在主机处理一部分后刷新。"
        }
    }
}

struct PendingInteractionIndex {
    struct Snapshot { let revision: UInt64; let known: Set<InteractionKey> }
    private struct Entry { let value: PendingInteraction; let revision: UInt64 }
    private var entries: [InteractionKey: Entry] = [:]
    private var order: [InteractionKey] = []
    private var completed: Set<InteractionKey> = []
    private var completionOrder: [InteractionKey] = []
    private var revision: UInt64 = 0
    private var historyFloor: UInt64 = 0
    private var dropRequestsUntilSnapshot = false
    private(set) var requiresSnapshot = true
    var values: [PendingInteraction] { order.compactMap { entries[$0]?.value } }
    var tombstoneCount: Int { completed.count }
    subscript(_ key: InteractionKey) -> PendingInteraction? { entries[key]?.value }
    func beginSnapshot() -> Snapshot { Snapshot(revision: revision, known: Set(entries.keys)) }
    func acceptsEvent(_ event: RemoteEvent) -> Bool {
        guard event.eventType.utf8.count <= 256 else { return false }
        if event.eventType.hasSuffix(".requested") { return true }
        guard event.eventType.hasSuffix(".completed") else { return false }
        // A completion may arrive before the corresponding snapshot/request, including new host types.
        return InteractionKind.allCases.contains { $0 != .unsupported && $0.completedEvent == event.eventType }
            || event.interactionRequestID != nil
    }
    /// Applies one live event. Returns false when the event named an interaction this phone cannot
    /// read: like Android, only that entry is skipped and every other request stays usable. Only
    /// exceeding the local capacity throws.
    @discardableResult
    mutating func observe(_ event: RemoteEvent) throws -> Bool {
        guard acceptsEvent(event) else { return true }
        revision &+= 1
        if event.eventType.hasSuffix(".completed") {
            let kind = InteractionKind.allCases.first(where: { $0 != .unsupported && $0.completedEvent == event.eventType }) ?? .unsupported
            guard let id = event.interactionRequestID, id.utf8.count <= 1024 else { return false }
            complete(InteractionKey(kind: kind, requestID: id, namespace: String(event.eventType.dropLast(".completed".count)))); return true
        }
        guard !dropRequestsUntilSnapshot else { return true }
        let parsed: PendingInteraction?
        do { parsed = try PendingInteraction.parse(event) } catch { return false }
        guard let request = parsed, !completed.contains(request.id) else { return true }
        try insert(request)
        return true
    }
    mutating func apply(_ requests: [PendingInteraction], snapshot: Snapshot) throws {
        guard snapshot.revision >= historyFloor else { throw InteractionError.staleSnapshot }
        guard requests.count <= 256, requests.reduce(0, { $0 + $1.textBytes }) <= 8 * 1024 * 1024 else { throw InteractionError.capacity }
        let pending = Set(requests.map(\.id))
        let alreadyCompleted = completed
        guard pending.count == requests.count else { throw TransportError.invalidResponse }
        // Requests observed after the request began are not removed by an older snapshot.
        for key in snapshot.known.subtracting(pending) where (entries[key]?.revision ?? 0) <= snapshot.revision { complete(key) }
        for request in requests where !alreadyCompleted.contains(request.id) {
            if let entry = entries[request.id], entry.revision > snapshot.revision { continue }
            try insert(request)
        }
        requiresSnapshot = false; dropRequestsUntilSnapshot = false
    }
    mutating func complete(_ key: InteractionKey) {
        revision &+= 1
        entries.removeValue(forKey: key); order.removeAll { $0 == key }
        if completed.insert(key).inserted { completionOrder.append(key) }
        if completionOrder.count > 512 {
            completed.remove(completionOrder.removeFirst())
            historyFloor = revision; requiresSnapshot = true; dropRequestsUntilSnapshot = true
        }
    }
    mutating func invalidate() { requiresSnapshot = true }
    /// Older hosts cannot return snapshots. Only this connection's observed requests remain usable.
    mutating func establishLiveOnlyBaseline() -> Bool {
        guard !dropRequestsUntilSnapshot else { return false }
        requiresSnapshot = false
        return true
    }
    private mutating func insert(_ request: PendingInteraction) throws {
        let size = entries.values.reduce(0) { $0 + $1.value.textBytes } - (entries[request.id]?.value.textBytes ?? 0) + request.textBytes
        guard (entries[request.id] != nil || entries.count < 256), size <= 8 * 1024 * 1024 else { requiresSnapshot = true; throw InteractionError.capacity }
        if entries[request.id] == nil { order.append(request.id) }
        entries[request.id] = Entry(value: request, revision: revision)
    }
}

/// The second line of a pending request row. Android shows only the target; request titles such as
/// "审批请求" are generic, so the conversation's title follows when this phone knows it from its
/// recent conversations. Session IDs are never shown.
enum PendingRequestRow {
    static func detail(targetName: String?, sessionTitle: String?) -> String? {
        let parts = [targetName, sessionTitle].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension RecentSessionStore {
    /// The title of a conversation of `target` this phone opened recently, if any.
    func sessionTitle(account: String?, target: String?, session: String?) -> String? {
        guard let account, let target, let session, !session.isEmpty else { return nil }
        let candidates = list(account: account) + [nil, RemoteMode.coding.rawValue, RemoteMode.office.rawValue]
            .compactMap { lastForTarget(account: account, target: target, mode: $0) }
        return candidates.first { $0.target == target && $0.session == session
            && !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }?.title
    }
}
