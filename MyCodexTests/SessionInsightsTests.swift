import XCTest
@testable import MyCodex

/// Android `SessionInsightsTest`: session statistics and goals (`conversation.statistics.v1`,
/// `conversation.goals.v1`).
final class SessionInsightsTests: XCTestCase {
    private func payload(_ extra: [String: JSONValue] = [:]) -> JSONValue {
        .object(["sessionId": .string("session-1"), "title": .string("测试会话"), "goalVersion": .string("none")].merging(extra) { $1 })
    }

    func testStatisticsPreserveMissingValuesAndLargeExactCounts() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let data = try SessionInsights(payload(["totalTokens": .int(9_007_199_254_740_993), "cachedInputTokens": .int(0),
                                                "inputTokens": .string("1200"), "createdAt": .string("2026-12-07T12:30:00Z"),
                                                "lastActiveAt": .string("昨天")]), timeZone: zone)
        XCTAssertTrue(data.lines.contains("累计 Token：9,007,199,254,740,993"))
        XCTAssertTrue(data.lines.contains("缓存输入 Token：0"))
        XCTAssertTrue(data.lines.contains("输入 Token：1,200"))
        XCTAssertTrue(data.lines.contains("上下文窗口：暂无数据"))
        XCTAssertTrue(data.lines.contains("创建时间：2026-12-07 20:30:00"))
        XCTAssertTrue(data.lines.contains("最后活动：昨天"), "Unparseable times are shown as sent")
        XCTAssertEqual(data.lines.first, "标题：测试会话")
        XCTAssertEqual(data.lines.last, "尚未设置目标")
        XCTAssertNil(data.goal)
        XCTAssertFalse(data.goalSupported); XCTAssertFalse(data.canManageGoal)
    }

    func testGoalLinesMatchAndroid() throws {
        let data = try SessionInsights(payload(["goalVersion": .string("g1"), "goalSupported": .bool(true), "canManageGoal": .bool(true),
            "goal": .object(["objective": .string("完成这个测试目标"), "status": .string("budget_limited"), "tokenBudget": .int(50_000),
                             "tokensUsed": .int(1234), "timeUsedSeconds": .int(3_725)])]))
        XCTAssertEqual(SessionInsights.goalLines(data.goal), ["目标：完成这个测试目标", "状态：预算已用尽", "已用 Token：1,234",
                                                             "Token 预算：50,000", "耗时：1 小时 2 分 5 秒"])
        XCTAssertEqual(SessionInsights.statusText("Active"), "进行中")
        XCTAssertEqual(SessionInsights.statusText("complete"), "已完成")
        XCTAssertEqual(SessionInsights.statusText("future-state"), "future-state")
        XCTAssertEqual(SessionInsights.statusText(""), "暂无数据")
        XCTAssertEqual(SessionInsights.goalLines(SessionGoal(objective: "x", status: "paused", tokenBudget: nil, tokensUsed: nil, timeUsedSeconds: nil)).suffix(3),
                       ["已用 Token：暂无数据", "Token 预算：未指定", "耗时：暂无数据"])
    }

    func testBudgetsMatchDesktopUnitsWithoutFloatingPointRounding() throws {
        XCTAssertNil(try SessionInsights.parseBudget(" "))
        XCTAssertEqual(try SessionInsights.parseBudget("0.5"), 5000)
        XCTAssertEqual(try SessionInsights.parseBudget("0.00011"), 2)
        XCTAssertEqual(try SessionInsights.parseBudget("1000"), 10_000_000)
        XCTAssertEqual(try SessionInsights.parseBudget(" 5 "), 50_000)
        XCTAssertEqual(SessionInsights.formatBudget(5000), "0.5")
        XCTAssertEqual(SessionInsights.formatBudget(50_000), "5")
        XCTAssertEqual(SessionInsights.formatBudget(nil), "")
        for bad in ["-1", "0", "1000.1", "NaN", "Infinity", "1e-999999999", "12345678901234567890123456789012345", "1,5", "."] {
            XCTAssertThrowsError(try SessionInsights.parseBudget(bad), bad)
        }
    }

    func testCodingAndOfficeUseTheirOwnCommandsAndRetryKeepsOperationIdentity() async throws {
        for mode in RemoteMode.allCases {
            let gateway = InsightsGateway { command in
                RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: command.type + ".result",
                            payload: self.payload(["goalSaved": .bool(true), "started": .bool(false)]))
            }
            let repository = SessionInsightsRepository(gateway: gateway, mode: mode)
            let command = repository.mutation(session: "session-1", version: "none", clear: false, objective: "完成这个测试目标", budget: 5000)
            let result = await repository.execute(command)
            XCTAssertTrue(result.goalSaved); XCTAssertFalse(result.started)
            XCTAssertEqual(gateway.commands.first?.type, mode.rawValue + ".session.goal.set")
            XCTAssertEqual(command.timeout, 60)
            XCTAssertEqual(command.payload["tokenBudget"], .int(5000))
            XCTAssertEqual(command.payload["expectedGoalVersion"], .string("none"))
            let clear = repository.mutation(session: "session-1", version: "g1", clear: true)
            XCTAssertEqual(clear.type, mode.rawValue + ".session.goal.clear")
            XCTAssertEqual(clear.payload["objective"], .string("")); XCTAssertEqual(clear.payload["tokenBudget"], .null)
            _ = await repository.load(session: "session-1", goal: false)
            _ = await repository.load(session: "session-1", goal: true)
            XCTAssertEqual(gateway.commands.suffix(2).map(\.type), [mode.rawValue + ".session.statistics.get", mode.rawValue + ".session.goal.get"])
        }
    }

    /// Android `android-goal-<UUID>`: every goal action has its own operation ID; "核实上次操作"
    /// sends the same command again (same request and operation IDs, which Windows' cached answer
    /// carries). Identical content never shares an ID, so an old unanswered write cannot be matched
    /// to a later action.
    func testEachGoalActionHasItsOwnOperationID() throws {
        let repository = SessionInsightsRepository(gateway: InsightsGateway { _ in throw TransportError.timeout }, mode: .office)
        let first = repository.mutation(session: "session-1", version: "none", clear: false, objective: "完成这个测试目标")
        let same = repository.mutation(session: "session-1", version: "none", clear: false, objective: "完成这个测试目标")
        let operation = try XCTUnwrap(first.operationID)
        XCTAssertTrue(OperationID.isValid(operation))
        XCTAssertNotEqual(same.operationID, operation)
        XCTAssertEqual(first.timeout, 60)
        XCTAssertFalse(PendingRemoteWrites.protectedCommands.contains(first.type), "An explicit ID bypasses the content-derived one")
    }

    /// After a timed-out "设置并开始" only "核实上次操作" is offered, and it sends the very same
    /// command (request and operation IDs), which Windows answers from its cached first result.
    @MainActor
    func testVerifyingAnUnconfirmedGoalResendsTheSameCommand() async throws {
        var timeouts = 1
        let gateway = InsightsGateway { command in
            if command.type.hasSuffix("goal.set") {
                if timeouts > 0 { timeouts -= 1; throw TransportError.timeout }
                return RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: command.type + ".result",
                                   payload: self.payload(["goalSaved": .bool(true), "started": .bool(false), "goalSupported": .bool(true), "canManageGoal": .bool(true)]))
            }
            return RemoteEvent(requestId: command.requestID, eventType: command.type + ".result",
                               payload: self.payload(["goalSupported": .bool(true), "canManageGoal": .bool(true)]))
        }
        let session = try Conversation(.object(["id": .string("session-1"), "workspaceId": .string("w"), "title": .string("测试会话")]))
        let page = SessionInsightsViewController(session: session, goals: true) { SessionInsightsRepository(gateway: gateway, mode: .coding) }
        page.loadViewIfNeeded()
        func views() -> [UIView] { sequence(first: [page.view!]) { level in let next = level.flatMap(\.subviews); return next.isEmpty ? nil : next }.joined().map { $0 } }
        func view<T: UIView>(_ id: String) -> T? { views().first { $0.accessibilityIdentifier == id } as? T }
        func status() -> String? { (view("insights.status") as UILabel?)?.text }
        func waitFor(_ text: String) async throws {
            for _ in 0..<500 where status() != text { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertEqual(status(), text)
        }
        try await waitFor("已刷新。")
        let objective: UITextView = try XCTUnwrap(view("insights.objective"))
        objective.text = "完成这个测试目标"
        let set: UIButton = try XCTUnwrap(view("insights.set"))
        set.sendActions(for: .primaryActionTriggered)
        try await waitFor("请求超时，执行结果尚未确认。请核实上次操作，避免重复启动。")
        let retry: UIButton = try XCTUnwrap(view("insights.retry"))
        XCTAssertFalse(retry.isHidden); XCTAssertFalse(set.isEnabled); XCTAssertFalse(objective.isEditable)
        retry.sendActions(for: .primaryActionTriggered)
        try await waitFor("目标已设置，但未确认启动。请进入会话检查执行状态。")
        let writes = gateway.commands.filter { $0.type == "coding.session.goal.set" }
        XCTAssertEqual(writes.count, 2)
        XCTAssertEqual(writes[1].requestID, writes[0].requestID)
        XCTAssertEqual(writes[1].operationID, writes[0].operationID)
        XCTAssertNotNil(writes[0].operationID)
        XCTAssertTrue(retry.isHidden)
    }

    func testLegacyHostAndMismatchedSessionNeverReportSuccess() async {
        var legacy = true
        let gateway = InsightsGateway { command in
            if legacy { throw TransportError.remote("unsupported_command") }
            return RemoteEvent(requestId: command.requestID, eventType: command.type + ".result", payload: .object(["sessionId": .string("different"), "goalVersion": .string("none")]))
        }
        let repository = SessionInsightsRepository(gateway: gateway, mode: .office)
        let old = await repository.load(session: "session-1", goal: true)
        XCTAssertEqual(old.error, "unsupported_command")
        XCTAssertEqual(SessionInsightsRepository.errorText(old.error), "请更新电脑端 MyCodex 后重试。")
        legacy = false
        let mismatched = await repository.load(session: "session-1", goal: false)
        XCTAssertEqual(mismatched.error, "invalid_response")
        XCTAssertNil(mismatched.data)
    }

    func testFailuresMapToAndroidCodesAndText() {
        XCTAssertEqual(SessionInsightsRepository.code(TransportError.timeout), "request_timeout")
        XCTAssertEqual(SessionInsightsRepository.code(TransportError.disconnected), "unavailable")
        XCTAssertEqual(SessionInsightsRepository.code(TransportError.remote("goal_changed")), "goal_changed")
        XCTAssertEqual(SessionInsightsRepository.code(TransportError.invalidResponse), "invalid_response")
        let texts: [String: String] = [
            "goal_not_supported": "电脑当前运行时不支持目标模式，请在电脑上检查运行时。",
            "session_busy": "会话正在执行或压缩，请停止后再修改目标。",
            "goal_changed": "目标已在电脑或其他设备上改变，请刷新后重新确认。",
            "invalid_goal": "目标需为 6 至 4000 个字符，预算需为有效正数。",
            "request_timeout": "请求超时，执行结果尚未确认。请核实上次操作，避免重复启动。",
            "session_not_found": "这条会话已不存在，请返回会话列表刷新。",
            "workspace_not_found": "工作区当前不可用。",
            "unavailable": "电脑连接不可用，请连接后重试。",
            "goal_not_confirmed": "读取或操作失败，请检查电脑连接后重试。"]
        for (code, text) in texts { XCTAssertEqual(SessionInsightsRepository.errorText(code), text, code) }
    }

    /// 统计 and 目标 are hidden once the connected host's capabilities lack them, including an
    /// older host without `host.capabilities.get`; unknown capabilities keep them.
    @MainActor
    func testRowActionsFollowHostCapabilities() {
        let both: JSONValue = .object(["capabilities": .array([.string("conversation.statistics.v1"), .string("conversation.goals.v1")])])
        let paging: JSONValue = .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])])
        XCTAssertTrue(SessionsViewController.hostSupports("conversation.goals.v1", capabilities: both, known: true))
        XCTAssertFalse(SessionsViewController.hostSupports("conversation.goals.v1", capabilities: paging, known: true))
        XCTAssertFalse(SessionsViewController.hostSupports("conversation.statistics.v1", capabilities: .null, known: true))
        XCTAssertTrue(SessionsViewController.hostSupports("conversation.statistics.v1", capabilities: .null, known: false))
    }

    func testInvalidNumbersAndOversizedTextAreRejected() {
        for bad in [payload(["totalTokens": .int(-1)]), payload(["totalTokens": .double(1.5)]), payload(["totalTokens": .string("12abc")]),
                    payload(["goal": .object(["objective": .string(String(repeating: "x", count: 4001))])]),
                    payload(["goal": .object(["status": .string("active")])]),
                    payload(["title": .string(String(repeating: "标", count: 4097))]),
                    payload(["goalVersion": .null]), payload(["sessionId": .int(1)])] {
            XCTAssertThrowsError(try SessionInsights(bad))
        }
    }
}

private final class InsightsGateway: RemoteGateway, @unchecked Sendable {
    let respond: (RemoteCommand) throws -> RemoteEvent
    var commands: [RemoteCommand] = []
    init(_ respond: @escaping (RemoteCommand) throws -> RemoteEvent) { self.respond = respond }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        let event = try respond(command)
        if let code = event.errorCode { throw TransportError.remote(code) }
        return event
    }
}
