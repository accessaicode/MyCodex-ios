import XCTest
@testable import MyCodex

/// Android `SessionInsightsTest`: session statistics and goals (`conversation.statistics.v1`,
/// `conversation.goals.v1`).
final class SessionInsightsTests: XCTestCase {
    private func payload(_ extra: [String: JSONValue] = [:]) -> JSONValue {
        .object(["sessionId": .string("session-1"), "title": .string("测试会话"), "goalVersion": .string("none")].merging(extra) { $1 })
    }

    @MainActor
    func testReadableAssistantReplyUsesLocalPreferenceAndKeepsCode() throws {
        let suite = "test.markdown." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = LocalPreferences(defaults: defaults)
        XCTAssertTrue(settings.simplifyMarkdown)
        let raw = "# **标题**\n> - [文档](https://example.org/a(b)) 和 `x_y`\n```sh\necho **x** | cat\n```\n|列|状态|\n|:---|---:|\n|a|*完成*|"
        XCTAssertEqual(ReadableMarkdown.display(raw, assistant: true, enabled: settings.simplifyMarkdown),
                       "标题\n文档 和 x_y\necho **x** | cat\n列，状态\na，完成")
        XCTAssertEqual(ReadableMarkdown.display(raw, assistant: false, enabled: true), raw)
        settings.simplifyMarkdown = false
        XCTAssertFalse(LocalPreferences(defaults: defaults).simplifyMarkdown)
        XCTAssertEqual(ReadableMarkdown.display(raw, assistant: true, enabled: settings.simplifyMarkdown), raw)
        let code = "示例\n\n    # 注释\n    print(__name__)"
        XCTAssertEqual(ReadableMarkdown.display(code, assistant: true, enabled: true), code)
        let long = String(repeating: "**a ", count: 2000)
        XCTAssertEqual(ReadableMarkdown.display(long, assistant: true, enabled: true), long)
    }

    /// Nothing the assistant wrote may get lost: many readers only hear this text.
    func testReadableReplyKeepsEveryWord() {
        func display(_ text: String) -> String { ReadableMarkdown.display(text, assistant: true, enabled: true) }
        XCTAssertEqual(display("运行：\n```npm install```\n再**重启**"), "运行：\nnpm install\n再重启")
        XCTAssertEqual(display("```js\nlet a = `x`\n```\n**好**"), "let a = `x`\n好")
        XCTAssertEqual(display("| # | 耗时 |\n|:-:|-:|\n| > 100 ms | 慢 |\n| - | 无 |"), "# ， 耗时\n> 100 ms ， 慢\n- ， 无")
        XCTAssertEqual(display("- **`**kwargs`** 和 **见 `src/**/*.ts`**：***重要***，**[文档](https://example.org)**，``a`b``"),
                       "**kwargs 和 见 src/**/*.ts：重要，文档，a`b")
        XCTAssertEqual(display("**注意：**用 iOS**必须**，**Bold**text，**使用 `2**10` 计算**"), "注意：用 iOS必须，Boldtext，使用 2**10 计算")
        XCTAssertEqual(display("**2026 年** 改了**3**个文件，**1. 标题**"), "2026 年 改了3个文件，1. 标题")
        XCTAssertEqual(display("| 名称 |\n|---|\n| a\\|b | `c\\|d` |"), "名称\na|b ， c|d")
        for text in ["2**10 = 1024，2**20 = 1048576", "f(**kwargs) 改成 g(**kwargs)", "src/**/*.ts、**/*.js 和 lib/**/*.js", "*.swift、*.m，/tmp/*/a 和 /var/*/b",
                     "__dirname、__filename，__init__.py 在 __pycache__/", "价格 ~~100~~ 80 元", "2*3*4，a * b，snake_case_name",
                     "(x1-x2)**2 + (y1-y2)**2", "(a+b)**2 = a**2 + 2ab", "f(**opts) 和 {**a, 'x': 1}", "长*宽*高，变量_名_称"] {
            XCTAssertEqual(display(text), text)
        }
    }

    private func command(_ extra: [String: JSONValue] = [:]) -> JSONValue {
        .object(["id": .string("cmd"), "kind": .string("command"), "label": .string("build"),
                 "status": .string("running"), "elapsedMs": .int(500), "command": .string("build"),
                 "directory": .string("/project"), "outputAvailable": .bool(true), "output": .string("中文🥇"),
                 "cursor": .string("c1"), "reset": .bool(false), "more": .bool(true),
                 "truncated": .bool(false)].merging(extra) { $1 })
    }

    func testActivityCursorStatusAndReset() throws {
        let first = try CommandActivity(command(), id: "cmd", previous: nil)
        let status = command(["output": .string(""), "status": .string("failed"), "exitCode": .int(1)])
        let paused = try CommandActivity(status, id: "cmd", previous: first, loadMore: false)
        XCTAssertEqual(paused.cursor, "c1")
        XCTAssertEqual(paused.chunks, ["中文🥇"])
        XCTAssertTrue(paused.more)
        XCTAssertFalse(paused.row.running)
        XCTAssertTrue(paused.row.progress.contains("退出码 1"))
        let last = command(["output": .string("error"), "cursor": .string("c2"), "more": .bool(false)])
        let complete = try CommandActivity(last, id: "cmd", previous: paused)
        XCTAssertEqual(complete.chunks.joined(), "中文🥇error")
        XCTAssertEqual(complete.readingBlocks, ["中文🥇error"])
        XCTAssertThrowsError(try CommandActivity(last, id: "cmd", previous: complete))
        let reset = try CommandActivity(command(["reset": .bool(true)]), id: "cmd", previous: complete)
        XCTAssertEqual(reset.chunks, ["中文🥇"])
        XCTAssertThrowsError(try CommandActivity(command(), id: "other", previous: nil))
        XCTAssertThrowsError(try CommandActivity(command(["output": .string(String(repeating: "x", count: 4097))]),
                                                id: "cmd", previous: nil))
        XCTAssertThrowsError(try SessionActivities(payload(["activities": .array([command(), command()]),
                                                           "limited": .bool(false), "historyUnavailable": .bool(false)])))
    }

    func testReadingBlockBoundaryDoesNotAddAnEmptyLine() throws {
        let part = String(repeating: "x", count: 4096)
        let first = try CommandActivity(command(["output": .string(part)]), id: "cmd", previous: nil)
        let second = try CommandActivity(command(["output": .string(part), "cursor": .string("c2")]), id: "cmd", previous: first)
        let last = try CommandActivity(command(["output": .string("\n下一行"), "cursor": .string("c3"), "more": .bool(false)]),
                                       id: "cmd", previous: second)
        XCTAssertEqual(last.readingBlocks, [part + part, "下一行"])
    }

    func testReadingBlocksSplitWindowsLines() throws {
        let first = try CommandActivity(command(["output": .string("\r\n")]), id: "cmd", previous: nil)
        XCTAssertEqual(first.readingBlocks, [])
        let second = try CommandActivity(command(["output": .string("一\r\n二\r\n三\r"), "cursor": .string("c2")]), id: "cmd", previous: first)
        let last = try CommandActivity(command(["output": .string("\n四"), "cursor": .string("c3"), "more": .bool(false)]), id: "cmd", previous: second)
        XCTAssertEqual(last.readingBlocks, ["一\r\n二", "三", "四"])
        XCTAssertEqual(last.chunks.joined(), "\r\n一\r\n二\r\n三\r\n四")
    }

    /// The pages themselves: the list, a command, 加载更多输出, and a lost connection that comes back.
    @MainActor
    func testActivityPagesReadMoreAndFollowTheConnection() async throws {
        let long = command(["output": .string("第一段\r\n")])
        var restarted = false
        let gateway = InsightsGateway { request in
            switch request.type {
            case "host.capabilities.get":
                return RemoteEvent(eventType: "host.capabilities.result",
                                   payload: .object(["capabilities": .array([.string("conversation.activities.v1")])]))
            case "coding.session.activities.list":
                return RemoteEvent(eventType: request.type + ".result", payload: self.payload([
                    "activities": .array([self.command(), self.command(["id": .string("f"), "kind": .string("file")])]),
                    "limited": .bool(false), "historyUnavailable": .bool(false)]))
            default:
                let activity: JSONValue = restarted && request.payload["cursor"].stringValue != nil
                    ? self.command(["output": .string(""), "cursor": .string("c0"), "reset": .bool(true)])
                    : request.payload["statusOnly"].boolValue == true ? self.command(["output": .string("")])
                    : request.payload["cursor"].stringValue == nil ? long
                    : self.command(["output": .string("第二段"), "cursor": .string("c2"), "more": .bool(false), "status": .string("completed")])
                return RemoteEvent(eventType: request.type + ".result", payload: self.payload(["activity": activity]))
            }
        }
        var repository: ConversationRepository? = ConversationRepository(gateway: gateway, mode: .coding)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let list = ActivitiesViewController(session: "session-1") { repository }
        let navigation = UINavigationController(rootViewController: list)
        window.rootViewController = navigation; window.isHidden = false
        defer { window.isHidden = true }
        func rows(_ page: UITableViewController) -> [String] {
            (0..<(page.tableView.numberOfSections == 0 ? 0 : page.tableView.numberOfRows(inSection: 0))).compactMap {
                page.tableView.dataSource?.tableView(page.tableView, cellForRowAt: IndexPath(row: $0, section: 0)).accessibilityLabel
            }
        }
        func eventually(_ line: UInt = #line, _ done: () -> Bool) async throws {
            for _ in 0..<800 where !done() { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertTrue(done(), line: line)
        }
        try await eventually { rows(list) == ["命令，build，执行中，500 毫秒", "文件更改，build，执行中，500 毫秒"] }
        list.tableView(list.tableView, didSelectRowAt: IndexPath(row: 1, section: 0))
        XCTAssertTrue(navigation.topViewController === list, "Only a command has a page")
        list.tableView(list.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
        let page = try XCTUnwrap(navigation.topViewController as? ActivitiesViewController)
        try await eventually { rows(page).suffix(2) == ["第一段", "加载更多输出"] }

        repository = nil
        NotificationCenter.default.post(name: .environmentChanged, object: nil)
        try await eventually { rows(page).first == "目标尚未连接，重新连接后自动刷新。" }
        XCTAssertEqual(page.navigationItem.rightBarButtonItem?.isEnabled, false)
        XCTAssertTrue(rows(page).contains("第一段"), "What was read stays on the page")
        repository = ConversationRepository(gateway: gateway, mode: .coding)
        NotificationCenter.default.post(name: .environmentChanged, object: nil)
        try await eventually { rows(page).first == "执行中，500 毫秒" && page.navigationItem.rightBarButtonItem?.isEnabled == true }

        // The computer was restarted and refuses the old cursor: 刷新 reads the command from its beginning.
        restarted = true
        try await eventually { rows(page).first == "读取或操作失败，请检查电脑连接后重试。" && page.navigationItem.rightBarButtonItem?.isEnabled == true }
        let refresh = try XCTUnwrap(page.navigationItem.rightBarButtonItem)
        UIApplication.shared.sendAction(try XCTUnwrap(refresh.action), to: refresh.target, from: nil, for: nil)
        try await eventually { rows(page).first == "执行中，500 毫秒" && rows(page).suffix(2) == ["第一段", "加载更多输出"] }
        restarted = false

        let more = try XCTUnwrap(rows(page).firstIndex(of: "加载更多输出"))
        page.tableView(page.tableView, didSelectRowAt: IndexPath(row: more, section: 0))
        try await eventually { rows(page).suffix(3) == ["复制结果", "第一段", "第二段"] }
        XCTAssertEqual(page.navigationItem.rightBarButtonItem?.isEnabled, true)
    }

    func testActivityReadsRespectSessionCapabilityAndMode() async throws {
        let id = "0123456789abcdef0123456789abcdef"
        for mode in RemoteMode.allCases {
            let gateway = InsightsGateway { request in
                if request.type == "host.capabilities.get" {
                    return RemoteEvent(eventType: "host.capabilities.result",
                                       payload: .object(["capabilities": .array([.string("conversation.activities.v1")])]))
                }
                let row = self.command(["id": .string(id)])
                if request.type == mode.command("session.activity.read") {
                    return RemoteEvent(eventType: request.type + ".result",
                                       payload: self.payload(["activity": self.command(["id": .string(id), "output": .string("")])]))
                }
                return RemoteEvent(eventType: request.type + ".result",
                                   payload: self.payload(["activities": .array([row]),
                                                         "limited": .bool(false), "historyUnavailable": .bool(false)]))
            }
            let repo = ConversationRepository(gateway: gateway, mode: mode)
            let result = try await repo.activityResponse(session: "session-1")
            XCTAssertEqual(try SessionActivities(result).rows.first?.id, id)
            let first = try CommandActivity(command(["id": .string(id)]), id: id, previous: nil)
            let response = try await repo.activityResponse(session: "session-1", id: id, cursor: first.cursor, statusOnly: true)
            let detail = try CommandActivity(response["activity"], id: id, previous: first, loadMore: false)
            XCTAssertEqual(detail.chunks, first.chunks)
            XCTAssertEqual(gateway.commands.last?.payload["activityId"], .string(id))
            XCTAssertEqual(gateway.commands.last?.payload["cursor"], .string(first.cursor))
            XCTAssertEqual(gateway.commands.map(\.type), ["host.capabilities.get", mode.command("session.activities.list"),
                                                          mode.command("session.activity.read")])
            XCTAssertEqual(gateway.commands.last?.payload["statusOnly"], .bool(true))
            do {
                _ = try await repo.activityResponse(session: "other")
                XCTFail("Accepted another session")
            } catch TransportError.invalidResponse {}
            let legacy = ConversationRepository(gateway: InsightsGateway { _ in throw TransportError.remote("unsupported_command") },
                                                mode: mode)
            do {
                _ = try await legacy.activityResponse(session: "session-1")
                XCTFail("A legacy host must report an update requirement")
            } catch TransportError.remote("unsupported_command") {}
        }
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
