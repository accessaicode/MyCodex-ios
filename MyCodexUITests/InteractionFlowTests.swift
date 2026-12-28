import XCTest

/// Approval, plan and tool-input requests: shown over the chat or opened from 任务提醒.
@MainActor
final class InteractionFlowTests: MyCodexUITestCase {
    func testApprovalOpensOverChatCanWaitAndCompletes() throws {
        let app = launchSignedIn(); openCodingChat(app)
        let row = app.buttons["conversation.pendingRequest"]
        XCTAssertTrue(row.waitForExistence(timeout: 8), "The request belonging to this session is offered in the chat")
        XCTAssertEqual(row.label, "待处理：审批请求")
        row.tap()
        XCTAssertTrue(app.navigationBars["审批请求"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["是否允许运行合成检查？"].exists)
        // The sheet hides the chat, so (unlike Android's dialog) it names the computer.
        XCTAssertEqual(app.staticTexts["interaction-target"].label, "目标：" + Self.targetTitle)
        // Like Android's dialog over the chat: no raw session ID and no "核对状态".
        XCTAssertFalse(app.staticTexts["会话：session"].exists)
        XCTAssertFalse(app.buttons["核对状态"].exists)
        let allow = app.buttons["interaction-choice-allow_once"]
        XCTAssertTrue(allow.exists)
        XCTAssertEqual(allow.label, "允许一次")
        XCTAssertFalse(app.buttons["interaction-choice-deny"].exists, "A choice the protocol does not define is not offered")
        attachScreenshot(app, "审批请求")

        // 稍后处理 leaves the request pending and returns to the chat.
        app.buttons["interaction-later"].tap()
        assertAbsent(app.navigationBars["审批请求"])
        XCTAssertTrue(app.navigationBars[Self.session].exists)
        XCTAssertTrue(row.waitForExistence(timeout: 5))

        row.tap()
        XCTAssertTrue(app.buttons["interaction-choice-allow_once"].waitForExistence(timeout: 5))
        app.buttons["interaction-choice-allow_once"].tap()
        // Once the host confirms the request is done, the dialog over the chat closes by itself.
        assertAbsent(app.navigationBars["审批请求"], timeout: 8)
        assertAbsent(row, timeout: 8)
        attachScreenshot(app, "审批结果")

        selectTab("tab.coding", in: app, toRoot: true)
        openWorkMenu(app)
        XCTAssertTrue(app.cells["workMenu.inbox"].staticTexts["2 项待处理"].waitForExistence(timeout: 5))
        app.cells["workMenu.inbox"].tap()
        XCTAssertTrue(app.navigationBars["任务提醒"].waitForExistence(timeout: 5))
        let pending = app.cells.matching(identifier: "inbox.pending")
        XCTAssertTrue(pending.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(pending.count, 2)
        XCTAssertFalse(pending.containing(.staticText, identifier: "审批请求").firstMatch.exists)
    }

    func testPlanUsesOnlyHostProvidedActionAndCompletesIndependently() throws {
        let app = launchSignedIn(); openPendingFromInbox("计划已生成", in: app)
        let plan = app.textViews["interaction-details"]
        XCTAssertTrue(plan.waitForExistence(timeout: 5))
        XCTAssertEqual(plan.value as? String, "先检查，再运行测试。")
        XCTAssertFalse(app.staticTexts["详细信息"].exists, "Android shows a plan's text right after its question")
        XCTAssertFalse(app.buttons["interaction-choice-continue"].exists, "The host did not offer continue for this request")
        XCTAssertFalse(app.buttons["interaction-choice-allow_once"].exists)
        XCTAssertTrue(app.buttons["interaction-later"].exists)
        revealAndTap(app.buttons["interaction-choice-execute"], in: app)
        assertCompleted(app)
        attachScreenshot(app, "计划确认完成")
        goBack(app)
        XCTAssertTrue(app.navigationBars["待处理交互"].waitForExistence(timeout: 5))
        assertAbsent(app.cells["interaction-row-plan-1"])
        XCTAssertTrue(app.cells["interaction-row-approval-1"].exists)
        XCTAssertTrue(app.cells["interaction-row-tool-1"].exists)
    }

    func testToolChoiceAndFreeTextSurviveRefreshAndReachHost() throws {
        let app = launchSignedIn(); openPendingFromInbox("计划模式", in: app)
        let detailed = app.buttons["详细说明"]
        XCTAssertTrue(detailed.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["简洁说明"].exists)
        XCTAssertFalse(app.buttons["其他"].exists, "This question forbids arbitrary answers")
        XCTAssertFalse(app.textViews["interaction-answer-format"].exists)
        revealAndTap(detailed, in: app)
        XCTAssertTrue(detailed.isSelected)
        let answer = app.textViews["interaction-answer-answer"]
        XCTAssertEqual(answer.label, "请输入合成项目名称")
        revealAndTap(answer, in: app); answer.typeText("合成项目 中文")
        revealAndTap(app.buttons["核对状态"], in: app)
        XCTAssertEqual(answer.value as? String, "合成项目 中文")
        XCTAssertTrue(detailed.isSelected, "Refreshing keeps the chosen option")
        revealAndTap(app.buttons["interaction-submit"], in: app)
        assertCompleted(app)
        XCTAssertEqual(answer.value as? String, "合成项目 中文", "Completion must not erase the submitted answer")
        attachScreenshot(app, "工具输入完成")
        goBack(app)
        XCTAssertTrue(app.navigationBars["待处理交互"].waitForExistence(timeout: 5))
        assertAbsent(app.cells["interaction-row-tool-1"])
        XCTAssertTrue(app.cells["interaction-row-approval-1"].exists)
        XCTAssertTrue(app.cells["interaction-row-plan-1"].exists)

        selectTab("tab.coding", in: app, toRoot: true)
        openCodingChat(app)
        XCTAssertTrue(message("已收到工具回答：detailed；合成项目 中文", in: app).waitForExistence(timeout: 8),
                      "The fixture host must receive both the chosen wire value and the exact free text")
    }

    func testToolLaterKeepsAnswerAndCancelLeavesOtherRequestsPending() throws {
        let app = launchSignedIn(); openPendingFromInbox("计划模式", in: app)
        let answer = app.textViews["interaction-answer-answer"]
        revealAndTap(answer, in: app); answer.typeText("暂时保留的输入")
        // 稍后处理 returns to the list and keeps what was typed for this request.
        revealAndTap(app.buttons["interaction-later"], in: app)
        XCTAssertTrue(app.navigationBars["待处理交互"].waitForExistence(timeout: 5))
        let row = app.cells["interaction-row-tool-1"]
        XCTAssertTrue(row.waitForExistence(timeout: 5)); row.tap()
        XCTAssertTrue(app.navigationBars["计划模式"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textViews["interaction-answer-answer"].value as? String, "暂时保留的输入")
        XCTAssertTrue(app.buttons["interaction-submit"].isEnabled)

        let cancel = app.buttons["interaction-cancel"]
        XCTAssertEqual(cancel.label, "取消")
        revealAndTap(cancel, in: app)
        assertCompleted(app)
        XCTAssertFalse(app.buttons["interaction-submit"].isEnabled)
        attachScreenshot(app, "工具输入取消")
        goBack(app)
        XCTAssertTrue(app.navigationBars["待处理交互"].waitForExistence(timeout: 5))
        assertAbsent(app.cells["interaction-row-tool-1"])
        XCTAssertTrue(app.cells["interaction-row-approval-1"].exists)
        XCTAssertTrue(app.cells["interaction-row-plan-1"].exists)
    }

    // MARK: Helpers

    private func revealAndTap(_ element: XCUIElement, in app: XCUIApplication) {
        XCTAssertTrue(element.waitForExistence(timeout: 5))
        waitFor(element, "enabled == true")
        for _ in 0..<8 {
            if element.isHittable { element.tap(); return }
            // The Chinese keyboard also exposes a scroll view for its candidates.
            // Target the form, and drag outside its nested editable text views.
            let scroll = app.scrollViews["interaction.content"]
            XCTAssertTrue(scroll.exists)
            scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.8))
                .press(forDuration: 0.05, thenDragTo: scroll.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.2)))
        }
        XCTFail("The requested native interaction control must be reachable by scrolling")
    }

    private func assertCompleted(_ app: XCUIApplication) {
        waitFor(app.staticTexts["interaction-status"], "label CONTAINS %@", "已处理")
    }
}
