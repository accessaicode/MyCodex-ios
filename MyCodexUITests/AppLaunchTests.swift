import XCTest

@MainActor
final class AppLaunchTests: MyCodexUITestCase {
    /// Production composition (no fixture arguments).
    func testLaunchPerformance() {
        let app = XCUIApplication()
        let options = XCTMeasureOptions(); options.iterationCount = 3
        measure(metrics: [XCTApplicationLaunchMetric(waitUntilResponsive: true)], options: options) {
            app.launch(); app.terminate()
        }
    }

    /// Without a Cloud session the app shows only the account forms (Android `MyCodexApp`).
    func testSignedOutLaunchShowsSignInPageWithoutTabs() throws {
        let app = launchSignedOut()
        XCTAssertFalse(app.buttons["tab.coding"].exists, "No shell before sign-in")
        XCTAssertFalse(app.buttons["shell.menu"].exists)
        let identifier = app.textFields["account.identifier"]
        XCTAssertTrue(identifier.exists)
        XCTAssertEqual(identifier.label, "邮箱或手机号")
        let password = app.secureTextFields["account.password"]
        XCTAssertTrue(password.exists)
        XCTAssertEqual(password.label, "密码")
        XCTAssertEqual(app.buttons["account.submit"].label, "登录")
        XCTAssertFalse(app.buttons["注册"].exists, "Accounts are created on the computer")
        XCTAssertEqual(app.staticTexts["account.registerHint"].label, "还没有账号？请先在电脑上的 MyCodex 注册。")
        XCTAssertTrue(app.buttons["account.reset"].exists)
        identifier.tap(); identifier.typeText("fixture@example.test")
        attachScreenshot(app, "登录页")

        // 找回密码 keeps the typed identifier and asks for a six-digit code before it can submit.
        app.buttons["account.reset"].tap()
        XCTAssertTrue(app.navigationBars["找回密码"].waitForExistence(timeout: 5))
        XCTAssertEqual(app.textFields["account.identifier"].value as? String, "fixture@example.test")
        XCTAssertEqual(app.secureTextFields["account.password"].label, "设置新密码（至少八个字符）")
        XCTAssertTrue(app.textFields["account.code"].exists)
        XCTAssertEqual(app.textFields["account.code"].label, "六位验证码")
        XCTAssertEqual(app.buttons["account.sendCode"].label, "获取验证码")
        XCTAssertTrue(app.buttons["account.sendCode"].isEnabled)
        XCTAssertEqual(app.buttons["account.submit"].label, "找回密码")
        XCTAssertFalse(app.buttons["account.submit"].isEnabled, "A new password needs a sent code")
        XCTAssertFalse(app.buttons["tab.coding"].exists)
        attachScreenshot(app, "找回密码页")
        goBack(app)
        XCTAssertTrue(app.navigationBars["登录 MyCodex 账号"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["tab.coding"].exists)
    }

    /// Signed in: 编程 / 办公 / 我的, the work navigation button on each tab root and the target
    /// title only on the work tabs.
    func testSignedInShellTabs() throws {
        let app = launchSignedIn()
        for (identifier, title, workPage) in [("tab.coding", "编程", true), ("tab.office", "办公", true), ("tab.profile", "我的", false)] {
            let tab = app.buttons[identifier]
            XCTAssertTrue(tab.waitForExistence(timeout: 5))
            XCTAssertEqual(tab.label, title)
            tab.tap()
            let bar = app.navigationBars[title]
            XCTAssertTrue(bar.waitForExistence(timeout: 5))
            XCTAssertEqual(bar.buttons["shell.menu"].label, "打开工作导航")
            XCTAssertEqual(bar.buttons["shell.target"].exists, workPage)
            if workPage {
                // What it shows is the label; "切换目标" is the hint VoiceOver reads after a pause.
                XCTAssertEqual(bar.buttons["shell.target"].label, "目标：" + Self.targetTitle)
                XCTAssertTrue(bar.staticTexts[Self.targetTitle].exists)
            }
        }
        // 办公 shows the single office workspace's sessions directly, with 新建会话 in its top bar.
        selectTab("tab.office", in: app)
        XCTAssertTrue(sessionCell(Self.session, in: app).waitForExistence(timeout: 8))
        XCTAssertTrue(app.navigationBars["办公"].buttons["新建会话"].exists)
    }
}
