import XCTest

/// Session settings from the chat menu, the current target's settings and account pages, and the
/// phone's own settings.
@MainActor
final class SettingsFlowTests: MyCodexUITestCase {
    private static let cues = ["turnCompleted", "subAgentCompleted", "approvalRequested", "messageSent"]

    func testOfficeSettingsAccountAndPreferences() throws {
        let app = launchSignedIn()
        selectTab("tab.office", in: app)
        let session = sessionCell(Self.session, in: app)
        XCTAssertTrue(session.waitForExistence(timeout: 8)); session.tap()
        waitForChat(Self.session, in: app)

        // Office chats offer the session menu without the coding-only thread actions.
        openChatMenu(app)
        for item in ["模型与权限", "恢复默认", "开启计划模式", "复制已加载的消息"] { XCTAssertTrue(app.buttons[item].exists, item) }
        XCTAssertFalse(app.buttons["完整分叉"].exists)
        XCTAssertFalse(app.buttons["压缩上下文"].exists)
        app.buttons["模型与权限"].tap()
        XCTAssertTrue(app.navigationBars["模型与权限"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.cells["settings.model.0"].staticTexts["测试模型"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["settings.scope"].staticTexts["仅对当前会话生效"].exists)
        XCTAssertTrue(app.staticTexts["settings.scope"].staticTexts[Self.session].exists, "The session is named in the page")
        try audit(app, "办公会话模型与权限")
        goBack(app); goBack(app)
        XCTAssertTrue(app.navigationBars["办公"].waitForExistence(timeout: 5))

        // The current target's settings.
        openWorkPage("targetSettings", in: app)
        let settingsTitle = "当前目标设置"
        XCTAssertTrue(app.navigationBars[settingsTitle].waitForExistence(timeout: 5))
        let defaults = app.cells["settings.defaults"]
        XCTAssertTrue(defaults.waitForExistence(timeout: 8))
        XCTAssertTrue(defaults.staticTexts["默认模型与权限"].exists)
        // "名称 …… 值" rows, like iOS Settings: no "当前：" and no explanation sentence.
        XCTAssertTrue(defaults.staticTexts["fixture-model，只读"].exists)
        XCTAssertTrue(app.cells["settings.customApproval"].staticTexts["1 类权限，0 条命令前缀"].exists)
        XCTAssertEqual(app.cells["settings.official"].staticTexts.count, 1, "Codex 高级设置 has no explanation line")
        XCTAssertTrue(app.cells["settings.official"].staticTexts["Codex 高级设置"].exists)
        XCTAssertTrue(app.staticTexts["settings.runtime"].staticTexts["合成环境"].exists)
        defaults.tap()
        XCTAssertTrue(app.navigationBars["默认模型与权限"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.cells["settings.model"].staticTexts["测试模型"].exists)
        XCTAssertTrue(app.cells["settings.approval"].staticTexts["只读"].exists)
        // Android shows "保存" only once the page has a change.
        let defaultsBar = app.navigationBars["默认模型与权限"]
        assertAbsent(defaultsBar.buttons["保存"])
        attachScreenshot(app, "当前目标设置")
        // A change shows "保存"; going back without saving drops it (Android `DiscardDraftOnLeave`).
        app.cells["settings.approval"].tap()
        let choice = app.cells["settings.choice.1"]
        XCTAssertTrue(choice.waitForExistence(timeout: 5)); choice.tap()
        XCTAssertTrue(app.cells["settings.approval"].staticTexts["自动"].waitForExistence(timeout: 5))
        XCTAssertTrue(defaultsBar.buttons["保存"].waitForExistence(timeout: 5))
        goBack(app)
        XCTAssertTrue(app.navigationBars[settingsTitle].waitForExistence(timeout: 5))
        defaults.tap()
        XCTAssertTrue(app.cells["settings.approval"].staticTexts["只读"].waitForExistence(timeout: 5), "Unsaved change dropped")
        assertAbsent(defaultsBar.buttons["保存"])
        goBack(app)
        XCTAssertTrue(app.navigationBars[settingsTitle].waitForExistence(timeout: 5))
        goBack(app)

        // 模型账号与用量 is read-only; an API-key host shows its third-party provider quota.
        openWorkPage("usage", in: app)
        XCTAssertTrue(app.navigationBars["模型账号与用量"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["提供商：合成提供商"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.staticTexts["刷新完成"].exists, "A finished refresh is announced, not kept on the page")
        for line in ["提供商：合成提供商", "方案：按量套餐", "剩余额度：12.5 USD", "总额度：100 USD"] {
            XCTAssertTrue(app.staticTexts[line].exists, line)
        }
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH '更新时间：2026-12-0'")).firstMatch.exists)
        assertAbsent(app.staticTexts["当前认证为 API 配置。用户中心仅适用于 ChatGPT 账号。"])
        XCTAssertTrue(app.cells["settings.refresh"].exists)
        try audit(app, "模型账号与用量")
        goBack(app)

        // The MyCodex account and the phone's settings.
        selectTab("tab.profile", in: app)
        app.cells["settings.cloudAccount"].tap()
        XCTAssertTrue(app.navigationBars["账号与安全"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["account.identifierInfo"].label, "登录账号：fixture@example.test")
        for id in ["contacts", "changePassword", "logout", "delete"] { XCTAssertTrue(app.buttons["account." + id].exists, id) }
        attachScreenshot(app, "账号与安全")
        goBack(app)
        app.cells["settings.local"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        for (id, title, chosen) in [("system", "跟随系统", true), ("light", "浅色", false), ("dark", "深色", false)] {
            let row = app.cells["settings.theme." + id]
            XCTAssertTrue(row.staticTexts[title].exists, title)
            XCTAssertEqual(row.isSelected, chosen, title)
        }
        for cue in Self.cues { XCTAssertTrue(app.switches["settings.sound." + cue + ".switch"].exists, cue) }
        attachScreenshot(app, "本机设置")
    }

    /// 模型提供商: the current provider is marked, a switch asks first and reports what the computer says.
    func testModelProvidersSwitchAfterConfirmation() throws {
        let app = launchSignedIn()
        openWorkPage("providers", in: app)
        XCTAssertTrue(app.navigationBars["模型提供商"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["当前提供商：合成提供商"].waitForExistence(timeout: 8))
        let backup = app.cells["settings.provider.p2"]
        XCTAssertTrue(backup.staticTexts["第三方 API，backup-model"].exists)
        XCTAssertTrue(app.staticTexts["缺少 API Key，请在电脑上填写，第三方 API，other-model"].exists)
        try audit(app, "模型提供商")
        attachScreenshot(app, "模型提供商")

        backup.tap()
        let question = app.alerts["切换提供商"]
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.buttons["取消"].tap()
        XCTAssertTrue(app.staticTexts["当前提供商：合成提供商"].waitForExistence(timeout: 5))
        backup.tap()
        XCTAssertTrue(question.waitForExistence(timeout: 5))
        question.buttons["切换"].tap()
        XCTAssertTrue(app.staticTexts["已切换到「备用提供商」。"].waitForExistence(timeout: 8))
        attachScreenshot(app, "模型提供商已切换")
    }

    /// The settings pages group their rows under headings (Android section titles). Every missing
    /// heading is reported, not only the first.
    func testSettingsPagesShowSectionHeadings() throws {
        continueAfterFailure = true
        let app = launchSignedIn()
        // Known app defect: `SettingsListController` overrides `tableView(_:titleForHeaderInSection:)`,
        // but its table's data source is a plain `UITableViewDiffableDataSource`, so the override is
        // never called and no `Section.title` of any settings page is shown or spoken.
        openWorkPage("targetSettings", in: app)
        XCTAssertTrue(app.cells["settings.defaults"].waitForExistence(timeout: 8))
        attachScreenshot(app, "当前目标设置标题")
        XCTAssertTrue(app.tables.staticTexts["当前设备"].exists, "当前目标设置: heading 当前设备")
        goBack(app)

        openWorkPage("usage", in: app)
        XCTAssertTrue(app.staticTexts["提供商：合成提供商"].waitForExistence(timeout: 8))
        attachScreenshot(app, "模型账号与用量标题")
        XCTAssertFalse(app.tables.staticTexts[Self.targetTitle].exists, "模型账号与用量: no heading above the account (Android has none)")
        goBack(app)

        selectTab("tab.profile", in: app)
        app.cells["settings.local"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        attachScreenshot(app, "设置标题")
        XCTAssertTrue(app.tables.staticTexts["主题"].exists, "设置: heading 主题")
        XCTAssertTrue(app.tables.staticTexts["音效提示"].exists, "设置: heading 音效提示")
        XCTAssertFalse(app.descendants(matching: .any)["settings.background"].exists, "后台行为 is the sound group's footer")
        goBack(app)

        app.cells["settings.about"].tap()
        XCTAssertTrue(app.navigationBars["关于与帮助"].waitForExistence(timeout: 5))
        attachScreenshot(app, "关于与帮助标题")
        let version = app.tables.staticTexts.matching(NSPredicate(format: "label MATCHES %@", "MyCodex [0-9.]+")).firstMatch
        XCTAssertTrue(version.exists, "关于与帮助: heading MyCodex <version>")
    }

    func testCodingChatMenuOffersThreadActionsAndPlanMode() throws {
        let app = launchSignedIn(); openCodingChat(app)
        openChatMenu(app)
        for item in ["模型与权限", "恢复默认", "开启计划模式", "复制已加载的消息", "完整分叉", "压缩上下文"] {
            XCTAssertTrue(app.buttons[item].exists, item)
        }
        app.buttons["开启计划模式"].tap()
        openChatMenu(app)
        XCTAssertTrue(app.buttons["关闭计划模式"].waitForExistence(timeout: 5), "The host confirmed plan mode")

        app.buttons["完整分叉"].tap()
        XCTAssertTrue(app.navigationBars["完整分叉"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["将从当前完整会话历史创建分叉。"].exists)
        XCTAssertEqual(app.textFields["标题"].value as? String, Self.session + " 分叉")
        XCTAssertTrue(app.navigationBars["完整分叉"].buttons["创建"].isEnabled)
        app.navigationBars["完整分叉"].buttons["取消"].tap()
        assertAbsent(app.navigationBars["完整分叉"])

        openChatMenu(app)
        app.buttons["压缩上下文"].tap()
        let alert = app.alerts["压缩上下文"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["将请求 Windows 端压缩当前会话上下文。"].exists)
        alert.buttons["取消"].tap()
        assertAbsent(alert)
        waitForChat(Self.session, in: app)
    }

    func testFourFeedbackPreferencesAreIndependentAndPersistAcrossRelaunch() throws {
        var app = launchSignedIn()
        openLocalSettings(app)
        for (index, cue) in Self.cues.enumerated() {
            let toggle = soundSwitch(cue, in: app)
            XCTAssertEqual(toggle.value as? String, "1", cue)
            // Like iOS Settings, only the switch changes the setting; tapping the row's text does not.
            app.cells["settings.sound." + cue].staticTexts.firstMatch.tap()
            XCTAssertEqual(toggle.value as? String, "1", cue)
            toggle.tap()
            waitFor(toggle, "value == %@", "0", timeout: 3)
            // Turning one cue off leaves the cues after it on.
            for later in Self.cues[(index + 1)...] {
                XCTAssertEqual(soundSwitch(later, in: app).value as? String, "1", later)
            }
        }
        goBack(app)
        app.cells["settings.local"].tap()
        for cue in Self.cues { assertSound(cue, on: false, in: app) }

        // A relaunch reads the same fixture preferences again.
        app.terminate()
        app = launchSignedIn(["--ui-fixture-keep-local"])
        openLocalSettings(app)
        for cue in Self.cues { assertSound(cue, on: false, in: app) }
        let first = soundSwitch("turnCompleted", in: app)
        first.tap()
        waitFor(first, "value == %@", "1", timeout: 3)
        for cue in Self.cues.dropFirst() { assertSound(cue, on: false, in: app) }
        try audit(app, "本机设置开关")
    }

    /// On/off target settings are system switches: changing a permission category shows "保存",
    /// and turning on 快速模式 asks first, with "取消" turning the switch back off.
    func testTargetSettingSwitches() throws {
        let app = launchSignedIn()
        selectTab("tab.office", in: app)
        openWorkPage("targetSettings", in: app)
        let settingsTitle = "当前目标设置"
        XCTAssertTrue(app.navigationBars[settingsTitle].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["settings.runtime"].staticTexts[Self.targetTitle].waitForExistence(timeout: 8))
        try audit(app, "当前目标设置")

        let custom = app.cells["settings.customApproval"]
        XCTAssertTrue(custom.waitForExistence(timeout: 8)); custom.tap()
        let customBar = app.navigationBars["自定义权限"]
        XCTAssertTrue(customBar.waitForExistence(timeout: 5))
        // The target is named in the page's first row; the title stays short at large text sizes.
        XCTAssertTrue(app.staticTexts["settings.target"].staticTexts[Self.targetTitle].waitForExistence(timeout: 5))
        let read = app.switches["settings.permission.0.switch"]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        XCTAssertEqual(read.value as? String, "1")
        app.cells["settings.permission.0"].staticTexts["读取"].tap()
        XCTAssertEqual(read.value as? String, "1", "Tapping the row's text does not change it")
        assertAbsent(customBar.buttons["保存"])
        read.tap()
        waitFor(read, "value == %@", "0", timeout: 3)
        XCTAssertTrue(customBar.buttons["保存"].waitForExistence(timeout: 5))
        try audit(app, "自定义权限开关")
        goBack(app)
        XCTAssertTrue(app.navigationBars[settingsTitle].waitForExistence(timeout: 5))

        app.cells["settings.official"].tap()
        let officialBar = app.navigationBars["Codex 高级设置"]
        XCTAssertTrue(officialBar.waitForExistence(timeout: 5))
        // A setting's row shows only its value; its explanation is on its choice page.
        let summary = app.cells["settings.official.reasoning_summary"]
        XCTAssertTrue(summary.staticTexts["跟随默认"].exists)
        XCTAssertFalse(summary.staticTexts["控制支持模型是否返回推理摘要。"].exists)
        summary.tap()
        XCTAssertTrue(app.navigationBars["推理摘要"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tables.staticTexts["控制支持模型是否返回推理摘要。"].exists)
        goBack(app)
        XCTAssertTrue(officialBar.waitForExistence(timeout: 5))
        let fast = app.switches["settings.service_tier.switch"]
        reveal(fast, in: app.tables.firstMatch)
        XCTAssertEqual(fast.value as? String, "0")
        fast.tap()
        let ask = app.alerts["启用快速模式"]
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.buttons["取消"].tap()
        assertAbsent(ask)
        waitFor(fast, "value == %@", "0", timeout: 3)
        assertAbsent(officialBar.buttons["保存"])
        fast.tap()
        XCTAssertTrue(ask.waitForExistence(timeout: 5))
        ask.buttons["确认"].tap()
        waitFor(fast, "value == %@", "1", timeout: 3)
        XCTAssertTrue(officialBar.buttons["保存"].waitForExistence(timeout: 5))
        try audit(app, "Codex 高级设置开关")
    }

    // MARK: Helpers

    private func openChatMenu(_ app: XCUIApplication) {
        let menu = app.navigationBars.buttons["会话操作"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5))
        menu.tap()
        XCTAssertTrue(app.buttons["模型与权限"].waitForExistence(timeout: 5))
    }

    private func openLocalSettings(_ app: XCUIApplication) {
        selectTab("tab.profile", in: app)
        let local = app.cells["settings.local"]
        XCTAssertTrue(local.waitForExistence(timeout: 5)); local.tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
    }

    private func soundSwitch(_ cue: String, in app: XCUIApplication) -> XCUIElement {
        let toggle = app.switches["settings.sound." + cue + ".switch"]
        reveal(toggle, in: app.tables.firstMatch)
        return toggle
    }

    private func assertSound(_ cue: String, on: Bool, in app: XCUIApplication) {
        XCTAssertEqual(soundSwitch(cue, in: app).value as? String, on ? "1" : "0", cue)
    }
}
