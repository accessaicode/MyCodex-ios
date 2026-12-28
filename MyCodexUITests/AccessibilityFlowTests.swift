import XCTest

/// System accessibility audits on the main screens, the dark theme, bundled notices and the
/// largest accessibility text size in landscape.
@MainActor
final class AccessibilityFlowTests: MyCodexUITestCase {
    func testAuditSignInPages() throws {
        let app = launchSignedOut()
        try audit(app, "登录")
        app.buttons["account.reset"].tap()
        XCTAssertTrue(app.navigationBars["找回密码"].waitForExistence(timeout: 5))
        try audit(app, "找回密码")
    }

    func testAuditShellPages() throws {
        let app = launchSignedIn()
        try audit(app, "编程")
        openWorkMenu(app)
        try audit(app, "工作导航")
        app.navigationBars["工作导航"].buttons["workMenu.close"].tap()
        assertAbsent(app.navigationBars["工作导航"])

        app.navigationBars["编程"].buttons["shell.target"].tap()
        XCTAssertTrue(app.buttons["computers.target/" + Self.targetID].waitForExistence(timeout: 8))
        try audit(app, "切换目标")
        app.buttons["targets.close"].tap()
        assertAbsent(app.navigationBars["切换目标"])

        openWorkPage("computers", in: app)
        XCTAssertTrue(app.cells["computers.current"].staticTexts["当前目标：测试电脑（22222222） / Windows，已连接。"].waitForExistence(timeout: 8))
        try audit(app, "我的电脑")
        goBack(app)

        openWorkPage("inbox", in: app)
        XCTAssertTrue(app.cells["inbox.notice.notice-completed"].waitForExistence(timeout: 8))
        try audit(app, "任务提醒")
        goBack(app)

        openCodingSessions(app)
        try audit(app, "会话列表")

        selectTab("tab.office", in: app)
        XCTAssertTrue(sessionCell(Self.session, in: app).waitForExistence(timeout: 8))
        try audit(app, "办公")

        selectTab("tab.profile", in: app)
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 5))
        try audit(app, "我的")
        app.cells["settings.local"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        try audit(app, "设置")
        goBack(app)
        app.cells["settings.about"].tap()
        XCTAssertTrue(app.navigationBars["关于与帮助"].waitForExistence(timeout: 5))
        try audit(app, "关于与帮助")
    }

    func testAuditConnectedConversationAndInteraction() throws {
        let app = launchSignedIn(); openCodingChat(app)
        XCTAssertTrue(app.buttons["conversation.pendingRequest"].waitForExistence(timeout: 8))
        try audit(app, "会话")

        app.buttons["conversation.insert"].tap()
        XCTAssertTrue(app.navigationBars["插入插件或技能"].waitForExistence(timeout: 5))
        try audit(app, "插入插件或技能")
        app.tables.cells.staticTexts["插入插件"].tap()
        XCTAssertTrue(app.tables.cells.staticTexts["合成插件"].waitForExistence(timeout: 5))
        try audit(app, "插件")
        goBack(app)
        app.navigationBars["插入插件或技能"].buttons["关闭"].tap()
        assertAbsent(app.navigationBars["插入插件或技能"])

        app.buttons["conversation.pendingRequest"].tap()
        XCTAssertTrue(app.buttons["interaction-choice-allow_once"].waitForExistence(timeout: 5))
        let hierarchy = XCTAttachment(string: app.debugDescription); hierarchy.name = "审批无障碍层级"; hierarchy.lifetime = .keepAlways; add(hierarchy)
        try audit(app, "审批请求")
        app.buttons["interaction-later"].tap()
        assertAbsent(app.navigationBars["审批请求"])

        openFullMessage("长消息预览，打开后读取完整原文。", in: app)
        XCTAssertTrue(app.textViews["message.fullContent"].waitForExistence(timeout: 5))
        waitFor(app.textViews["message.fullContent"], "value BEGINSWITH %@", "正文内容。", timeout: 8)
        try audit(app, "完整消息")
    }

    func testDarkThemeAndBundledNotices() throws {
        let app = launchSignedIn()
        selectTab("tab.profile", in: app)
        app.cells["settings.local"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        let dark = app.cells["settings.theme.dark"]
        dark.tap()
        // The chosen theme has the system checkmark and "已选定" trait, not a state text.
        waitFor(dark, "isSelected == true", timeout: 3)
        XCTAssertFalse(app.cells["settings.theme.system"].isSelected)
        XCTAssertFalse(dark.staticTexts["已选中"].exists)
        try audit(app, "深色设置")
        goBack(app)

        app.cells["settings.about"].tap()
        XCTAssertTrue(app.navigationBars["关于与帮助"].waitForExistence(timeout: 5))
        app.cells["settings.privacyLicenses"].tap()
        XCTAssertTrue(app.navigationBars["隐私与许可"].waitForExistence(timeout: 5))
        try audit(app, "隐私与许可深色")
        for (id, title) in [("privacyNotice", "隐私说明"), ("thirdParty", "第三方许可")] {
            let row = app.cells["settings." + id]
            reveal(row, in: app.tables.firstMatch)
            row.tap()
            XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5))
            let text = app.textViews["notice.content"]
            XCTAssertTrue(text.waitForExistence(timeout: 5))
            waitFor(text, "value != %@ AND value != %@", "正在读取…", "暂时无法读取说明，请返回后重试。")
            XCTAssertGreaterThan((text.value as? String ?? "").count, 100, title + " is bundled in full")
            XCTAssertTrue(app.buttons["notice.copy"].isEnabled)
            try audit(app, title + "深色")
            goBack(app)
            XCTAssertTrue(app.navigationBars["隐私与许可"].waitForExistence(timeout: 5))
        }
    }

    func testLargestTextLandscapeKeyboardKeepsSendReachable() throws {
        let app = launchSignedIn(["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"])
        openCodingChat(app)
        XCUIDevice.shared.orientation = .landscapeLeft
        let input = app.textViews["conversation.input"]
        attachScreenshot(app, "最大字体横屏编辑区")
        let editorTree = XCTAttachment(string: app.debugDescription); editorTree.name = "横屏编辑层级"; editorTree.lifetime = .keepAlways; add(editorTree)
        XCTAssertTrue(input.exists && input.isHittable); input.tap(); input.typeText("大字体输入\n第二行\n第三行\n第四行")
        // A long draft scrolls inside the input instead of pushing the buttons away.
        let send = app.buttons["conversation.send"]
        XCTAssertTrue(send.isHittable)
        XCTAssertTrue(app.buttons["conversation.insert"].isHittable)
        attachScreenshot(app, "最大字体横屏键盘")
        send.tap()
        // With the keyboard up the list stays on its end, so the reply is in view.
        XCTAssertTrue(message("合成主机已完成任务。", in: app).waitForExistence(timeout: 8))
    }
}
