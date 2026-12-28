import Foundation

/// Android `SessionGoal` (`coding/SessionInsights.kt`).
struct SessionGoal: Equatable, Sendable {
    let objective: String
    let status: String
    let tokenBudget: Int64?
    let tokensUsed: Int64?
    let timeUsedSeconds: Int64?
}

/// Android `SessionInsights`: the statistics lines of one session and its goal, read from
/// `coding|office.session.statistics.get` and `.goal.get|set|clear` results.
struct SessionInsights: Equatable, Sendable {
    let sessionID: String
    let lines: [String]
    let goal: SessionGoal?
    /// The host's goal version ("none" without a goal); a set or clear must send it back.
    let goalVersion: String
    let goalSupported: Bool
    let canManageGoal: Bool

    /// Android `parseSessionInsights`: missing values read "暂无数据"; wrong types, negative counts
    /// and oversized text throw.
    init(_ json: JSONValue, timeZone: TimeZone = .current) throws {
        guard json.objectValue != nil, let id = try Self.text(json["sessionId"], 512),
              let version = try Self.text(json["goalVersion"], 256) else { throw TransportError.invalidResponse }
        var goal: SessionGoal?
        if json["goal"].objectValue != nil {
            let value = json["goal"]
            guard let objective = try Self.text(value["objective"], 4000) else { throw TransportError.invalidResponse }
            goal = SessionGoal(objective: objective, status: try Self.text(value["status"], 64) ?? "",
                               tokenBudget: try Self.count(value["tokenBudget"]), tokensUsed: try Self.count(value["tokensUsed"]),
                               timeUsedSeconds: try Self.count(value["timeUsedSeconds"]))
        }
        var lines: [String] = []
        for (key, label) in [("title", "标题"), ("threadId", "线程"), ("modelId", "模型"), ("reasoningEffort", "推理强度")] {
            lines.append("\(label)：\(try Self.text(json[key], 4096) ?? "暂无数据")")
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (key, label) in [("createdAt", "创建时间"), ("lastActiveAt", "最后活动"), ("queriedAt", "读取时间")] {
            let value = try Self.text(json[key], 80)
            lines.append("\(label)：\(value.map { UserCenterText.parseInstant($0).map(formatter.string) ?? $0 } ?? "暂无数据")")
        }
        for (key, label) in [("contextWindow", "上下文窗口"), ("totalTokens", "累计 Token"), ("inputTokens", "输入 Token"),
                             ("cachedInputTokens", "缓存输入 Token"), ("outputTokens", "输出 Token"), ("reasoningOutputTokens", "推理输出 Token"),
                             ("lastTotalTokens", "最近一轮总 Token"), ("lastInputTokens", "最近一轮输入 Token"),
                             ("lastCachedInputTokens", "最近一轮缓存输入 Token"), ("lastOutputTokens", "最近一轮输出 Token"),
                             ("lastReasoningOutputTokens", "最近一轮推理输出 Token")] {
            lines.append("\(label)：\(Self.formatCount(try Self.count(json[key])))")
        }
        lines += Self.goalLines(goal)
        sessionID = id; self.lines = lines; self.goal = goal; goalVersion = version
        goalSupported = json["goalSupported"].boolValue ?? false
        canManageGoal = json["canManageGoal"].boolValue ?? false
    }

    /// Android `goalDetailLines`.
    static func goalLines(_ goal: SessionGoal?) -> [String] {
        guard let goal else { return ["尚未设置目标"] }
        return ["目标：" + goal.objective, "状态：" + statusText(goal.status), "已用 Token：" + formatCount(goal.tokensUsed),
                "Token 预算：" + (goal.tokenBudget.map(formatCount) ?? "未指定"),
                "耗时：" + (goal.timeUsedSeconds.map { "\($0 / 3600) 小时 \($0 % 3600 / 60) 分 \($0 % 60) 秒" } ?? "暂无数据")]
    }

    /// Android `goalStatusText`.
    static func statusText(_ status: String) -> String {
        switch status.lowercased().replacingOccurrences(of: "_", with: "").replacingOccurrences(of: "-", with: "") {
        case "active": "进行中"
        case "paused": "已暂停"
        case "complete", "completed": "已完成"
        case "budgetlimited": "预算已用尽"
        case "blocked": "遇到阻塞"
        case "failed": "执行失败"
        default: status.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "暂无数据" : status
        }
    }

    static func formatCount(_ value: Int64?) -> String {
        guard let value else { return "暂无数据" }
        // Grouped by hand: NumberFormatter goes through Double and rounds counts above 2^53.
        var digits = String(value.magnitude), grouped = ""
        while digits.count > 3 { grouped = "," + digits.suffix(3) + grouped; digits.removeLast(3) }
        return (value < 0 ? "-" : "") + digits + grouped
    }

    /// Android `parseGoalBudget`: "万 Token" as a plain decimal (blank = none) to whole tokens,
    /// rounded up, more than 0 and at most 1000 万. Throws the message to show.
    static func parseBudget(_ text: String) throws(BudgetError) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        guard trimmed.utf16.count <= 32, trimmed.range(of: #"^[0-9]*(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              let units = Decimal(string: trimmed, locale: Locale(identifier: "en_US_POSIX")) else { throw BudgetError("预算请输入普通小数") }
        guard units > 0, units <= 1000 else { throw BudgetError("预算必须大于 0 且不超过 1000 万 Token") }
        var exact = units * 10_000, rounded = Decimal()
        NSDecimalRound(&rounded, &exact, 0, .up)
        return NSDecimalNumber(decimal: rounded).int64Value
    }
    struct BudgetError: Error, Equatable { let message: String; init(_ message: String) { self.message = message } }

    /// Android `formatGoalBudget`: whole tokens back to "万" for the field.
    static func formatBudget(_ tokens: Int64?) -> String {
        tokens.map { NSDecimalNumber(decimal: Decimal($0) / 10_000).stringValue } ?? ""
    }

    private static func text(_ value: JSONValue, _ limit: Int) throws -> String? {
        if value == .null { return nil }
        guard let text = value.stringValue, text.utf16.count <= limit else { throw TransportError.invalidResponse }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }

    /// A non-negative whole count, sent as a JSON integer or a decimal string.
    private static func count(_ value: JSONValue) throws -> Int64? {
        switch value {
        case .null: return nil
        case .int(let number) where number >= 0: return number
        case .string(let text): if let number = Int64(text), number >= 0 { return number }
        default: break
        }
        throw TransportError.invalidResponse
    }
}

/// Android `SessionInsightsResult`.
struct SessionInsightsResult: Sendable {
    var data: SessionInsights?
    var error: String?
    var goalSaved = false, started = false, cleared = false
}

/// Android `SessionInsightsRepository`. Each goal set or clear gets its own operation ID (Android
/// `android-goal-<UUID>`); "核实上次操作" repeats the same command and so the same ID, which the
/// host applies at most once. A new ID per action keeps an old unanswered write from being
/// matched to a later identical one; `expectedGoalVersion` guards a write repeated after that.
struct SessionInsightsRepository: Sendable {
    let gateway: any RemoteGateway
    let mode: RemoteMode

    func load(session: String, goal: Bool) async -> SessionInsightsResult {
        await execute(RemoteCommand(type: mode.command(goal ? "session.goal.get" : "session.statistics.get"),
                                    payload: .object(["sessionId": .string(session)])))
    }

    /// Android `mutation`: clear sends an empty objective and no budget.
    func mutation(session: String, version: String, clear: Bool, objective: String = "", budget: Int64? = nil) -> RemoteCommand {
        RemoteCommand(type: mode.command(clear ? "session.goal.clear" : "session.goal.set"),
                      payload: .object(["sessionId": .string(session), "expectedGoalVersion": .string(version),
                                        "objective": .string(objective), "tokenBudget": budget.map { .int($0) } ?? .null]),
                      operationID: OperationID.make(), timeout: 60)
    }

    func execute(_ command: RemoteCommand) async -> SessionInsightsResult {
        let event: RemoteEvent
        do { event = try await gateway.request(command) } catch { return SessionInsightsResult(error: Self.code(error)) }
        if let code = event.errorCode { return SessionInsightsResult(error: code) }
        guard event.eventType == command.type + ".result", let data = try? SessionInsights(event.payload),
              data.sessionID == command.payload["sessionId"].stringValue else { return SessionInsightsResult(error: "invalid_response") }
        return SessionInsightsResult(data: data, goalSaved: event.payload["goalSaved"].boolValue == true,
                                     started: event.payload["started"].boolValue == true, cleared: event.payload["cleared"].boolValue == true)
    }

    /// Android codes for a failed request: a host refusal keeps its code, a timeout is
    /// `request_timeout` and a missing or lost connection `unavailable`.
    static func code(_ error: any Error) -> String {
        switch error {
        case TransportError.remote(let code): TransportError.safeCode(code)
        case TransportError.timeout: "request_timeout"
        case TransportError.disconnected, TransportError.network, TransportError.closed(_), TransportError.queueFull: "unavailable"
        default: "invalid_response"
        }
    }

    /// Android `insightsError`.
    static func errorText(_ code: String?) -> String {
        switch code {
        case "unsupported_command": "请更新电脑端 MyCodex 后重试。"
        case "goal_not_supported": "电脑当前运行时不支持目标模式，请在电脑上检查运行时。"
        case "session_busy": "会话正在执行或压缩，请停止后再修改目标。"
        case "goal_changed": "目标已在电脑或其他设备上改变，请刷新后重新确认。"
        case "invalid_goal": "目标需为 6 至 4000 个字符，预算需为有效正数。"
        case "request_timeout": "请求超时，执行结果尚未确认。请核实上次操作，避免重复启动。"
        case "session_not_found": "这条会话已不存在，请返回会话列表刷新。"
        case "workspace_not_found": "工作区当前不可用。"
        case "unavailable": "电脑连接不可用，请连接后重试。"
        default: "读取或操作失败，请检查电脑连接后重试。"
        }
    }
}
