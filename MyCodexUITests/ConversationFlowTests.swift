import XCTest

/// Chat, full messages, plugin and skill references, and session creation and deletion.
@MainActor
final class ConversationFlowTests: MyCodexUITestCase {
    func testConversationSendAndFullContent() throws {
        let app = launchSignedIn(); openCodingChat(app)
        // The host truncated this message; its full text is read from the host.
        XCTAssertTrue(message("长消息预览，打开后读取完整原文。", in: app).waitForExistence(timeout: 5))
        openFullMessage("长消息预览，打开后读取完整原文。", in: app)
        let content = app.textViews["message.fullContent"]
        XCTAssertTrue(content.waitForExistence(timeout: 5))
        waitFor(content, "value BEGINSWITH %@", "正文内容。", timeout: 8)
        // Android: plain text, no status once read, "保存完整消息" at the bottom; the whole message
        // is loaded, so there is no "加载下一部分".
        XCTAssertFalse(app.staticTexts["message.status"].exists)
        XCTAssertFalse(app.buttons["message.loadNext"].exists)
        XCTAssertTrue(app.buttons["保存完整消息"].isEnabled)
        let nextPage = app.buttons["下一页"]
        XCTAssertTrue(nextPage.isEnabled, "Long text is split into reading pages")
        XCTAssertTrue((nextPage.value as? String)?.hasPrefix("阅读页 1/") == true)
        attachScreenshot(app, "完整消息")
        goBack(app)
        waitForChat(Self.session, in: app)

        let input = app.textViews["conversation.input"]
        let send = app.buttons["conversation.send"]
        XCTAssertFalse(send.isEnabled, "Nothing to send yet")
        input.tap(); input.typeText("中文输入\n第二行")
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(message("合成主机已完成任务。", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(message("中文输入\n第二行", in: app).exists, "The host received the exact multi-line text")
        waitFor(input, "value == %@", "")
        attachScreenshot(app, "已发送")
    }

    func testPluginAndSkillRemovalSendsOnlyRemainingHostReference() throws {
        let app = launchSignedIn(); openCodingChat(app)
        for (removed, retained, type, path) in [
            ("插件 合成插件", "技能 合成技能", "skill", "/synthetic/skills"),
            ("技能 合成技能", "插件 合成插件", "mention", "/synthetic/plugins")
        ] {
            insert("插件", item: "合成插件", in: app)
            insert("技能", item: "合成技能", in: app)
            XCTAssertTrue(app.buttons["移除插件 合成插件"].exists)
            XCTAssertTrue(app.buttons["移除技能 合成技能"].exists)

            // An inserted item is marked and cannot be inserted twice.
            openInsertSheet(app)
            app.tables.cells.staticTexts["插入插件"].tap()
            XCTAssertTrue(app.navigationBars["插件"].waitForExistence(timeout: 5))
            let inserted = app.tables.cells.containing(.staticText, identifier: "合成插件").firstMatch
            XCTAssertTrue(inserted.waitForExistence(timeout: 5))
            XCTAssertTrue(inserted.staticTexts["已插入"].exists)
            inserted.tap()
            XCTAssertTrue(app.navigationBars["插件"].exists, "Choosing an inserted item does nothing")
            XCTAssertTrue(app.navigationBars["插件"].buttons["关闭"].exists, "Android offers 关闭 on the catalog page too")
            goBack(app)
            app.navigationBars["插入插件或技能"].buttons["关闭"].tap()
            assertAbsent(app.navigationBars["插入插件或技能"])

            app.buttons["移除" + removed].tap()
            assertAbsent(app.buttons["移除" + removed])
            XCTAssertTrue(app.buttons["移除" + retained].exists)
            XCTAssertEqual(app.textViews["conversation.input"].value as? String, "")
            let send = app.buttons["conversation.send"]
            XCTAssertTrue(send.isEnabled, "A remaining host reference permits an attachment-only submission")
            reveal(send, in: app.scrollViews["conversation.composer"])
            send.tap()

            // The fixture echoes the received wire array after validating each reference.
            let expected = "合成主机收到引用（1）：" + type + "|" + path
            XCTAssertTrue(message(expected, in: app).waitForExistence(timeout: 8),
                          "The removed item must not reach the host; type and path must match the remaining catalog item")
            assertAbsent(app.buttons["移除" + retained], "Sent references leave the draft")
        }
    }

    func testCreatedSessionUsesHostReturnedTitleAndStaysOnList() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        let create = app.navigationBars["会话"].buttons["新建会话"]
        create.tap()
        var prompt = app.alerts["新建会话"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        var field = prompt.textFields.firstMatch
        XCTAssertEqual(field.value as? String, Self.codingWorkspace, "The title starts as the project name")
        replaceText(of: field, with: "临时标题")
        prompt.buttons["取消"].tap()
        assertAbsent(prompt)

        // 取消 discards the typed title, as on Android.
        create.tap()
        prompt = app.alerts["新建会话"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        field = prompt.textFields.firstMatch
        XCTAssertEqual(field.value as? String, Self.codingWorkspace)
        replaceText(of: field, with: "移动新会话")
        prompt.buttons["确定"].tap()
        assertAbsent(prompt)

        // The list stays open, reloads and contains the host's title once.
        let returnedTitle = "主机确认：移动新会话"
        let created = app.tables.cells.containing(.staticText, identifier: returnedTitle)
        XCTAssertTrue(created.firstMatch.waitForExistence(timeout: 8))
        XCTAssertTrue(app.navigationBars["会话"].exists, "Creating does not open the session")
        XCTAssertEqual(created.count, 1)
        XCTAssertTrue(sessionCell(Self.session, in: app).exists)
        attachScreenshot(app, "新建会话")
        created.firstMatch.tap()
        // This body is returned only when messages.list uses the newly assigned host ID.
        waitForChat(returnedTitle, in: app)
        XCTAssertTrue(message("主机新会话：created-coding-1", in: app).waitForExistence(timeout: 8))
    }

    /// Sessions are listed under date headings and searched by title on the phone; the one with a
    /// waiting request says so right after its title.
    func testSessionListSearchHeadingsAndPendingMark() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        createSession("登录页面", in: app)
        let session = sessionCell(Self.session, in: app), created = sessionCell("主机确认：登录页面", in: app)
        XCTAssertTrue(app.tables.staticTexts["今天"].exists)
        XCTAssertTrue(session.staticTexts["待处理，刚刚"].waitForExistence(timeout: 8))
        XCTAssertTrue(created.staticTexts["刚刚"].exists, "The usual branch is not named")
        try audit(app, "会话列表")

        let search = app.searchFields["sessions.search"]
        search.tap(); search.typeText("登录")
        assertAbsent(session)
        XCTAssertTrue(created.exists)
        XCTAssertTrue(app.navigationBars["会话"].exists, "Typing opens nothing")
        search.typeText("没有")
        XCTAssertTrue(app.staticTexts["没有匹配的会话"].waitForExistence(timeout: 5))
        assertAbsent(app.tables.staticTexts["今天"])
        try audit(app, "没有匹配的会话")
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 2))
        XCTAssertTrue(created.waitForExistence(timeout: 5))
        created.tap()
        waitForChat("主机确认：登录页面", in: app)
        goBack(app)
        XCTAssertTrue(created.waitForExistence(timeout: 5))
        XCTAssertEqual(search.value as? String, "登录", "The search is kept while reading a session")
        XCTAssertFalse(session.exists)
    }

    /// Android "删除会话": "删除“标题”？", the switch "同时删除本地历史记录" (off by default), 取消 / 删除.
    func testDeleteAsksLikeAndroidAndSendsTheHistoryChoice() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        for title in ["保留历史", "删除历史"] { createSession(title, in: app) }

        openDeletion(Self.session, in: app)
        attachScreenshot(app, "删除会话")
        app.buttons["deletion.cancel"].tap()
        assertDeletionDialogDismissed(in: app)
        XCTAssertTrue(sessionCell(Self.session, in: app).exists, "Cancelling deletes nothing")

        openDeletion("主机确认：保留历史", in: app)
        app.buttons["deletion.confirm"].tap()
        assertDeletionDialogDismissed(in: app)
        assertAbsent(sessionCell("主机确认：保留历史", in: app), timeout: 8)

        openDeletion("主机确认：删除历史", in: app)
        let history = app.switches["deletion.history"]
        history.tap()
        waitFor(history, "value == %@", "1")
        app.buttons["deletion.confirm"].tap()
        assertDeletionDialogDismissed(in: app)
        assertAbsent(sessionCell("主机确认：删除历史", in: app), timeout: 8)
        XCTAssertTrue(sessionCell(Self.session, in: app).exists, "Only the chosen sessions are deleted")

        // The fixture host records each request with the history choice it received.
        sessionCell(Self.session, in: app).tap()
        waitForChat(Self.session, in: app)
        XCTAssertTrue(message("主机已删除“主机确认：保留历史”：保留本地历史", in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(message("主机已删除“主机确认：删除历史”：删除本地历史", in: app).exists)
    }

    /// Android "会话操作" → 统计 / 目标 (`SessionInsightsDialog`): statistics read from the host,
    /// a goal set and started (the chat opens), then read back and cleared after a confirmation.
    func testSessionStatisticsAndGoalFromRowMenu() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        openRowAction("统计", on: Self.session, in: app)
        XCTAssertTrue(app.navigationBars["统计"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["上下文窗口：200,000"].waitForExistence(timeout: 8))
        for line in ["标题：" + Self.session, "输入 Token：10,000", "累计 Token：12,345", "尚未设置目标"] { XCTAssertTrue(app.staticTexts[line].exists, line) }
        XCTAssertTrue(app.staticTexts["insights.status"].label == "已刷新。")
        assertAbsent(app.textViews["insights.objective"])
        try audit(app, "会话统计")
        app.buttons["insights.close"].tap()
        assertAbsent(app.navigationBars["统计"])

        openRowAction("目标", on: Self.session, in: app)
        XCTAssertTrue(app.navigationBars["目标"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["尚未设置目标"].waitForExistence(timeout: 8))
        assertAbsent(app.buttons["insights.clear"], "No goal to clear yet")
        let objective = app.textViews["insights.objective"]
        objective.tap(); objective.typeText("完成这个测试会话的目标")
        let budget = app.textFields["insights.budget"]
        budget.tap(); budget.typeText("0.5")
        try audit(app, "会话目标")
        app.buttons["insights.set"].tap()
        // The host started the goal: the sheet closes and the session opens.
        waitForChat(Self.session, in: app)
        goBack(app)

        openRowAction("目标", on: Self.session, in: app)
        XCTAssertTrue(app.staticTexts["目标：完成这个测试会话的目标"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Token 预算：5,000"].exists)
        XCTAssertEqual(budget.value as? String, "0.5")
        app.buttons["insights.clear"].tap()
        let confirm = app.alerts["清除目标"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 5))
        confirm.buttons["清除"].tap()
        XCTAssertTrue(app.staticTexts["尚未设置目标"].waitForExistence(timeout: 8))
        XCTAssertEqual(app.staticTexts["insights.status"].label, "目标已清除。")
        app.buttons["insights.close"].tap()
        assertAbsent(app.navigationBars["目标"])
    }

    private func openRowAction(_ action: String, on title: String, in app: XCUIApplication) {
        let cell = sessionCell(title, in: app)
        XCTAssertTrue(cell.waitForExistence(timeout: 5))
        cell.press(forDuration: 1.2)
        let button = app.buttons[action]
        XCTAssertTrue(button.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["重命名"].exists)
        button.tap()
    }

    func testDeletingCodingSessionLeavesOfficeSession() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        openDeletion(Self.session, in: app)
        app.buttons["deletion.confirm"].tap()
        assertDeletionDialogDismissed(in: app)
        assertAbsent(sessionCell(Self.session, in: app), timeout: 8)
        XCTAssertEqual(app.tables.cells.count, 0)

        selectTab("tab.office", in: app)
        let office = sessionCell(Self.session, in: app)
        XCTAssertTrue(office.waitForExistence(timeout: 8), "The office session with the same ID is untouched")
        office.tap()
        waitForChat(Self.session, in: app)
        // The office session still reads its history, which now ends with the host's record.
        XCTAssertTrue(message("主机已删除“合成会话”：保留本地历史", in: app).waitForExistence(timeout: 8))
    }

    /// Android "编辑标题" disables 确定 while the title is blank.
    func testRenameKeepsConfirmDisabledForABlankTitle() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        let cell = sessionCell(Self.session, in: app)
        cell.press(forDuration: 1.2)
        let rename = app.buttons["重命名"]
        XCTAssertTrue(rename.waitForExistence(timeout: 5)); rename.tap()
        let prompt = app.alerts["编辑标题"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        let field = prompt.textFields.firstMatch
        XCTAssertEqual(field.value as? String, Self.session)
        let confirm = prompt.buttons["确定"]
        XCTAssertTrue(confirm.isEnabled)
        field.tap()
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: Self.session.count))
        waitFor(confirm, "enabled == false")
        field.typeText("新名称")
        waitFor(confirm, "enabled == true")
        prompt.buttons["取消"].tap()
        assertAbsent(prompt)
        XCTAssertTrue(sessionCell(Self.session, in: app).exists, "取消 renames nothing")
    }

    /// Android shows "还没有会话。可从右上角新建会话。" for an empty project; VoiceOver must reach it.
    func testEmptySessionListExplainsHowToCreateSession() throws {
        let app = launchSignedIn(); openCodingSessions(app)
        openDeletion(Self.session, in: app)
        app.buttons["deletion.confirm"].tap()
        assertDeletionDialogDismissed(in: app)
        assertAbsent(sessionCell(Self.session, in: app), timeout: 8)
        attachScreenshot(app, "空会话列表")
        let tree = XCTAttachment(string: app.debugDescription); tree.name = "空会话列表层级"; tree.lifetime = .keepAlways; add(tree)
        // Known app defect (SessionsViewController.updateControls): the empty state is drawn through
        // `contentUnavailableConfiguration` on a UITableViewController and is visible on screen, but it
        // is missing from the accessibility tree, so VoiceOver users never hear it.
        XCTAssertTrue(app.staticTexts["还没有会话。可从右上角新建会话。"].waitForExistence(timeout: 5),
                      "The visible empty-state text must be exposed to accessibility")
    }

    // MARK: Helpers

    private func openInsertSheet(_ app: XCUIApplication) {
        let plus = app.buttons["conversation.insert"]
        reveal(plus, in: app.scrollViews["conversation.composer"])
        XCTAssertEqual(plus.label, "插入插件或技能")
        plus.tap()
        XCTAssertTrue(app.navigationBars["插入插件或技能"].waitForExistence(timeout: 5))
    }

    /// ＋ → 插入插件/插入技能 → the item; the sheet closes with the item in the draft.
    private func insert(_ kind: String, item: String, in app: XCUIApplication) {
        openInsertSheet(app)
        app.tables.cells.staticTexts["插入" + kind].tap()
        XCTAssertTrue(app.navigationBars[kind].waitForExistence(timeout: 5))
        let row = app.tables.cells.containing(.staticText, identifier: item).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        assertAbsent(app.navigationBars["插入插件或技能"])
        XCTAssertTrue(app.buttons["移除\(kind) \(item)"].waitForExistence(timeout: 5))
    }

    private func replaceText(of field: XCUIElement, with text: String) {
        field.tap()
        let current = field.value as? String ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count) + text)
        XCTAssertEqual(field.value as? String, text)
    }

    private func createSession(_ title: String, in app: XCUIApplication) {
        app.navigationBars["会话"].buttons["新建会话"].tap()
        let prompt = app.alerts["新建会话"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 5))
        replaceText(of: prompt.textFields.firstMatch, with: title)
        prompt.buttons["确定"].tap()
        XCTAssertTrue(sessionCell("主机确认：" + title, in: app).waitForExistence(timeout: 8))
    }

    /// Long press on the row → 会话操作 → 删除 (Android rows have no menu button).
    private func openDeletion(_ title: String, in app: XCUIApplication) {
        let cell = sessionCell(title, in: app)
        XCTAssertTrue(cell.waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["管理会话：" + title].exists, "The row has no trailing menu button")
        cell.press(forDuration: 1.2)
        let delete = app.buttons["删除"]
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["重命名"].exists)
        XCTAssertTrue(app.buttons["归档"].exists)
        delete.tap()
        XCTAssertTrue(app.staticTexts["删除会话"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["删除“\(title)”？"].exists)
        let history = app.switches["deletion.history"]
        XCTAssertTrue(history.exists)
        XCTAssertEqual(history.label, "同时删除本地历史记录")
        XCTAssertEqual(history.value as? String, "0", "Android keeps the local history unless asked")
        XCTAssertEqual(app.buttons["deletion.cancel"].label, "取消")
        XCTAssertEqual(app.buttons["deletion.confirm"].label, "删除")
        XCTAssertTrue(app.buttons["deletion.confirm"].isEnabled)
    }

    private func assertDeletionDialogDismissed(in app: XCUIApplication) {
        assertAbsent(app.switches["deletion.history"])
        assertAbsent(app.buttons["deletion.confirm"])
    }
}
