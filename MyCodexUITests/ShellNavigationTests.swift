import XCTest

/// The signed-in shell: work navigation menu, target switcher, My Computers, task reminders and
/// 关于与帮助.
@MainActor
final class ShellNavigationTests: MyCodexUITestCase {
    /// The bottom tabs span the width in three equal parts with no gaps (from iOS 26 the system's
    /// floating capsule left empty space at both ends that VoiceOver could land on), and, like
    /// Android's bottom navigation, show only on a tab's root page.
    func testBottomTabsSpanTheWidthAndShowOnlyOnRootPages() throws {
        let app = launchSignedIn()
        let tabs = ["tab.coding", "tab.office", "tab.profile"].map { app.buttons[$0] }
        for tab in tabs { XCTAssertTrue(tab.waitForExistence(timeout: 5)); XCTAssertTrue(tab.isHittable) }
        XCTAssertTrue(tabs[0].isSelected)
        XCTAssertFalse(tabs[1].isSelected)
        if #available(iOS 26, *) {
            let window = app.windows.firstMatch.frame
            XCTAssertEqual(tabs[0].frame.minX, window.minX, accuracy: 1, "No empty space before the first tab")
            XCTAssertEqual(tabs[2].frame.maxX, window.maxX, accuracy: 1, "No empty space after the last tab")
            for (left, right) in zip(tabs, tabs.dropFirst()) {
                XCTAssertEqual(left.frame.maxX, right.frame.minX, accuracy: 1, "Adjacent tabs neither overlap nor leave a gap")
                XCTAssertEqual(left.frame.width, right.frame.width, accuracy: 1)
            }
        }
        attachScreenshot(app, "底部标签")

        // Every page above a tab's root hides the tabs; back on the root they return.
        openCodingSessions(app)
        assertAbsent(tabs[0], "会话列表 hides the tabs")
        sessionCell(Self.session, in: app).tap()
        waitForChat(Self.session, in: app)
        assertAbsent(tabs[0], "The chat hides the tabs")
        attachScreenshot(app, "会话无底部标签")
        goBack(app); goBack(app)
        XCTAssertTrue(tabs[0].waitForExistence(timeout: 5))
        XCTAssertTrue(tabs[0].isHittable)

        openWorkMenu(app)
        app.cells["workMenu.computers"].tap()
        XCTAssertTrue(app.navigationBars["我的电脑"].waitForExistence(timeout: 5))
        assertAbsent(tabs[0], "我的电脑 hides the tabs")
        goBack(app)

        selectTab("tab.profile", in: app)
        XCTAssertTrue(tabs[2].isSelected)
        app.cells["settings.local"].tap()
        XCTAssertTrue(app.navigationBars["设置"].waitForExistence(timeout: 5))
        assertAbsent(tabs[2], "设置 hides the tabs")
        goBack(app)
        XCTAssertTrue(tabs[2].waitForExistence(timeout: 5))
    }

    /// With the largest accessibility text the drawn tabs grow with their titles, still spanning
    /// the width; a root page scrolled to its end keeps its last row above them.
    func testBottomTabsGrowWithLargeText() throws {
        guard #available(iOS 26, *) else { throw XCTSkip("Before iOS 26 the system tab bar is used") }
        var app = launchSignedIn()
        let regular = app.buttons["tab.coding"].frame
        app.terminate()
        app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
        app.launch()
        let tab = app.buttons["tab.profile"]
        XCTAssertTrue(tab.waitForExistence(timeout: 10))
        attachScreenshot(app, "最大字号底部标签")
        XCTAssertGreaterThan(tab.frame.height, regular.height + 20, "The bar grows with its titles")
        XCTAssertEqual(tab.frame.width, regular.width, accuracy: 1, "Three equal tabs across the width")
        selectTab("tab.profile", in: app)
        let last = app.cells["settings.about"]
        XCTAssertTrue(last.waitForExistence(timeout: 5))
        for _ in 0..<4 { app.tables.firstMatch.swipeUp() }
        XCTAssertTrue(last.isHittable, "The last row can be reached")
        XCTAssertLessThanOrEqual(last.frame.maxY, tab.frame.minY + 1, "Root page content stays above the tabs")
    }

    /// The tabs follow the page actually on screen through interactive swipes back, and the
    /// selection follows tabs switched by the app itself.
    func testBottomTabsFollowSwipeBackAndProgrammaticSwitches() throws {
        let app = launchSignedIn()
        let coding = app.buttons["tab.coding"]
        openCodingSessions(app)
        assertAbsent(coding)
        // A short edge drag is cancelled: still on the session list, still without tabs.
        let edge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.5))
        edge.press(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 50, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
        XCTAssertTrue(app.navigationBars["会话"].waitForExistence(timeout: 5))
        assertAbsent(coding, "A cancelled swipe back keeps the tabs hidden")
        // A full swipe returns to the root, where the tabs come back.
        edge.press(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 330, dy: 0)), withVelocity: .fast, thenHoldForDuration: 0)
        XCTAssertTrue(app.navigationBars["编程"].waitForExistence(timeout: 5))
        XCTAssertTrue(coding.waitForExistence(timeout: 5))
        XCTAssertTrue(coding.isHittable)

        // A recent coding conversation opened from 办公 switches to 编程 by itself.
        openCodingChat(app)
        selectTab("tab.office", in: app)
        XCTAssertTrue(app.buttons["tab.office"].isSelected)
        openWorkPage("recent.0", in: app)
        waitForChat(Self.session, in: app)
        assertAbsent(coding, "The conversation hides the tabs")
        goBack(app); goBack(app)
        XCTAssertTrue(coding.waitForExistence(timeout: 5))
        XCTAssertTrue(coding.isSelected, "The tabs show the tab the app switched to")
        XCTAssertFalse(app.buttons["tab.office"].isSelected)
    }

    func testWorkMenuListsWorkPagesAndRecentConversations() throws {
        let app = launchSignedIn()
        openWorkMenu(app)
        let rows: [(String, String)] = [("inbox", "任务提醒"), ("computers", "我的电脑"), ("targetSettings", "当前目标设置"), ("usage", "模型账号与用量"),
                                      ("providers", "模型提供商")]
        for (id, title) in rows {
            let row = app.cells["workMenu." + id]
            XCTAssertTrue(row.waitForExistence(timeout: 5))
            XCTAssertTrue(row.staticTexts[title].exists)
            XCTAssertTrue(row.isEnabled)
        }
        XCTAssertTrue(app.cells["workMenu.inbox"].staticTexts["3 项待处理"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["最近会话"].exists, "No conversation has been opened yet")
        attachScreenshot(app, "工作导航")
        app.navigationBars["工作导航"].buttons["workMenu.close"].tap()
        assertAbsent(app.navigationBars["工作导航"])

        // A visited conversation becomes a recent one and reopens from the menu.
        openCodingChat(app)
        selectTab("tab.coding", in: app, toRoot: true)
        XCTAssertTrue(app.navigationBars["编程"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.cells["workspaces.continue"].staticTexts["继续上次会话"].waitForExistence(timeout: 5))
        openWorkMenu(app)
        XCTAssertTrue(app.staticTexts["最近会话"].waitForExistence(timeout: 5))
        let recent = app.cells["workMenu.recent.0"]
        XCTAssertTrue(recent.staticTexts[Self.session].exists)
        recent.tap()
        waitForChat(Self.session, in: app)
    }

    func testTargetChooserMarksCurrentTargetAndManagesComputers() throws {
        let app = launchSignedIn()
        let title = app.navigationBars["编程"].buttons["shell.target"]
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        XCTAssertTrue(app.navigationBars["切换目标"].waitForExistence(timeout: 5))
        let current = app.buttons["computers.target/" + Self.targetID]
        XCTAssertTrue(current.waitForExistence(timeout: 8))
        // The current target has the system checkmark and "已选定" trait, not a "✓ 当前目标" text.
        XCTAssertEqual(current.label, "Windows")
        XCTAssertTrue(current.isSelected)
        XCTAssertFalse(current.staticTexts["✓ 当前目标"].exists)
        XCTAssertTrue(app.tables["targets.list"].otherElements["测试电脑"].exists, "Targets are grouped under their computer")
        let manage = app.buttons["computers.manage"]
        XCTAssertTrue(manage.staticTexts["管理电脑"].exists)
        XCTAssertTrue(manage.staticTexts["配对与授权"].exists)
        attachScreenshot(app, "切换目标")

        // Choosing the current target again changes nothing and closes the sheet.
        current.tap()
        assertAbsent(app.navigationBars["切换目标"])
        XCTAssertTrue(app.navigationBars["编程"].exists)
        XCTAssertTrue(app.cells["workspace.workspace"].exists)

        title.tap()
        XCTAssertTrue(app.buttons["computers.manage"].waitForExistence(timeout: 8))
        app.buttons["computers.manage"].tap()
        assertAbsent(app.navigationBars["切换目标"])
        XCTAssertTrue(app.navigationBars["我的电脑"].waitForExistence(timeout: 5), "管理电脑 opens My Computers")
    }

    func testMyComputersShowsPairedComputerAndOpensItsTarget() throws {
        let app = launchSignedIn()
        openWorkPage("computers", in: app)
        XCTAssertTrue(app.navigationBars["我的电脑"].waitForExistence(timeout: 5))
        let current = app.cells["computers.current"]
        XCTAssertTrue(current.waitForExistence(timeout: 5))
        XCTAssertTrue(current.staticTexts["当前目标：测试电脑（22222222） / Windows，已连接。"].waitForExistence(timeout: 8))
        let list = app.tables["computers.list"]
        XCTAssertTrue(list.otherElements["测试电脑（22222222） · 在线"].exists)
        let open = app.buttons["computers.\(Self.computerID)/open"]
        // The section heading names the computer; its buttons do not repeat it.
        XCTAssertEqual(open.label, "打开电脑")
        let revoke = app.buttons["computers.\(Self.computerID)/revoke"]
        XCTAssertEqual(revoke.label, "解除配对")
        attachScreenshot(app, "我的电脑")

        // Revocation asks first; 返回 keeps the pairing.
        revoke.tap()
        let alert = app.alerts["解除配对？"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["这台手机将失去 测试电脑（22222222） 的所有目标。"].exists)
        alert.buttons["返回"].tap()
        assertAbsent(alert)
        XCTAssertTrue(open.exists)

        // Opening the computer connects its only target and returns to the work page.
        open.tap()
        assertAbsent(app.navigationBars["我的电脑"], timeout: 8)
        XCTAssertTrue(app.navigationBars["编程"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.cells["workspace.workspace"].waitForExistence(timeout: 8))
    }

    func testInboxListsPendingRequestsAndRemindersAndReturnsFromReminder() throws {
        let app = launchSignedIn()
        openWorkPage("inbox", in: app)
        XCTAssertTrue(app.navigationBars["任务提醒"].waitForExistence(timeout: 5))
        let pending = app.cells.matching(identifier: "inbox.pending")
        XCTAssertTrue(pending.firstMatch.waitForExistence(timeout: 8))
        XCTAssertEqual(pending.count, 3)
        for title in ["审批请求", "计划已生成", "计划模式"] {
            XCTAssertTrue(pending.containing(.staticText, identifier: title).firstMatch.exists, title)
        }
        XCTAssertTrue(app.staticTexts["待处理"].exists)
        let completed = app.cells["inbox.notice.notice-completed"]
        XCTAssertTrue(completed.waitForExistence(timeout: 8))
        XCTAssertTrue(completed.staticTexts["任务已完成"].exists)
        XCTAssertTrue(app.staticTexts["已完成"].exists)
        XCTAssertTrue(app.cells["inbox.notice.notice-approval"].staticTexts["历史审批提醒"].exists)
        XCTAssertTrue(app.staticTexts["其他目标与历史提醒"].exists)
        XCTAssertFalse(app.cells["inbox.reload"].exists, "Only a failed read needs a hand")
        attachScreenshot(app, "任务提醒")

        // A reminder opens its conversation; going back returns to the reminders.
        completed.tap()
        waitForChat(Self.session, in: app)
        goBack(app)
        XCTAssertTrue(app.navigationBars["任务提醒"].waitForExistence(timeout: 8), "Back from a reminder returns where it was opened")
        XCTAssertTrue(app.cells["inbox.notice.notice-completed"].exists)
    }

    func testAboutAndHelpSharesDiagnostics() throws {
        let app = launchSignedIn()
        selectTab("tab.profile", in: app)
        XCTAssertTrue(app.navigationBars["我的"].waitForExistence(timeout: 5))
        for (id, title) in [("cloudAccount", "MyCodex 账号"), ("local", "设置"), ("about", "关于与帮助")] {
            XCTAssertTrue(app.cells["settings." + id].staticTexts[title].exists, title)
        }
        XCTAssertTrue(app.cells["settings.cloudAccount"].staticTexts["f***@example.test"].exists, "The account identifier is masked")
        app.cells["settings.about"].tap()
        XCTAssertTrue(app.navigationBars["关于与帮助"].waitForExistence(timeout: 5))
        let diagnostics = app.cells["settings.diagnostics"]
        XCTAssertTrue(diagnostics.staticTexts["分享诊断日志"].exists)
        XCTAssertEqual(diagnostics.staticTexts.count, 1, "分享诊断日志 has no explanation line")
        // The version is the page heading only; 检查更新 does not repeat it (here it opens TestFlight; not tapped).
        let update = app.cells["settings.update"]
        XCTAssertTrue(update.staticTexts["检查更新"].exists)
        XCTAssertEqual(update.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "当前版本")).count, 0)
        XCTAssertTrue(app.cells["settings.privacyLicenses"].staticTexts["隐私与许可"].exists)
        for id in ["privacy", "permissions", "libraries", "privacyNotice", "thirdParty"] {
            XCTAssertFalse(app.descendants(matching: .any)["settings." + id].exists, id + " moved to 隐私与许可")
        }

        diagnostics.tap()
        let share = app.otherElements["ShareSheet.RemoteContainerView"]
        XCTAssertTrue(share.waitForExistence(timeout: 10), "The exported log opens the system share sheet")
        XCTAssertTrue(diagnostics.staticTexts["已打开系统分享，请选择 QQ、微信或其他应用发送日志。"].waitForExistence(timeout: 5))
        attachScreenshot(app, "分享诊断日志")
        app.otherElements["PopoverDismissRegion"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
        assertAbsent(share, timeout: 8)
        XCTAssertTrue(app.navigationBars["关于与帮助"].exists)

        app.cells["settings.privacyLicenses"].tap()
        XCTAssertTrue(app.navigationBars["隐私与许可"].waitForExistence(timeout: 5))
        for id in ["privacy", "permissions", "libraries"] { XCTAssertTrue(app.staticTexts["settings." + id].exists, id) }
        for id in ["privacyNotice", "thirdParty"] { XCTAssertTrue(app.cells["settings." + id].exists, id) }
        attachScreenshot(app, "隐私与许可")
        goBack(app)
        XCTAssertTrue(app.navigationBars["关于与帮助"].waitForExistence(timeout: 5))
    }
}
