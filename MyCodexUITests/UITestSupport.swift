import XCTest

/// Shared launch, navigation and assertion helpers for the MyCodex UI tests.
///
/// `--ui-fixture` composes the Debug-only harness (`MyCodex/Testing/UIHarness.swift`): a signed-in
/// fixture account with the paired computer "测试电脑", its target "Windows" and a synthetic
/// connection whose coding and office workspaces each hold the session "合成会话".
@MainActor
class MyCodexUITestCase: XCTestCase {
    static let targetID = "44444444-4444-4444-8444-444444444444"
    static let computerID = "22222222-2222-4222-8222-222222222222"
    static let codingWorkspace = "编程测试项目"
    static let session = "合成会话"
    static let targetTitle = "测试电脑 · Windows"

    override func setUp() async throws {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
    }
    override func tearDown() async throws { XCUIDevice.shared.orientation = .portrait }

    // MARK: Launching

    /// Launches the signed-in fixture and waits for the coding projects of its target.
    func launchSignedIn(_ extra: [String] = [], file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture"] + extra
        app.launch()
        XCTAssertTrue(app.cells["workspace.workspace"].waitForExistence(timeout: 10),
                      "The fixture target connects and lists its coding project", file: file, line: line)
        return app
    }

    /// Launches the fixture without a saved Cloud session.
    func launchSignedOut(file: StaticString = #filePath, line: UInt = #line) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--ui-fixture", "--ui-fixture-signed-out"]
        app.launch()
        XCTAssertTrue(app.navigationBars["登录 MyCodex 账号"].waitForExistence(timeout: 10), file: file, line: line)
        return app
    }

    // MARK: Navigation

    /// 编程 → 编程测试项目: the project's session list.
    func openCodingSessions(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let workspace = app.cells["workspace.workspace"]
        XCTAssertTrue(workspace.waitForExistence(timeout: 8), file: file, line: line)
        workspace.tap()
        XCTAssertTrue(app.navigationBars["会话"].waitForExistence(timeout: 5), file: file, line: line)
        // The project is named in the page's header, not the title, so large text does not cut it off.
        XCTAssertTrue(app.tables.staticTexts[Self.codingWorkspace].waitForExistence(timeout: 5), file: file, line: line)
        XCTAssertTrue(sessionCell(Self.session, in: app).waitForExistence(timeout: 5), file: file, line: line)
    }

    /// 编程 → 编程测试项目 → 合成会话.
    func openCodingChat(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        openCodingSessions(app, file: file, line: line)
        sessionCell(Self.session, in: app).tap()
        waitForChat(Self.session, in: app, file: file, line: line)
    }

    /// Android: a long press on a message opens 消息操作; 查看完整消息 opens the full message page.
    func openFullMessage(_ text: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let row = message(text, in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 8), file: file, line: line)
        row.press(forDuration: 1.0)
        let item = app.buttons["查看完整消息"]
        XCTAssertTrue(item.waitForExistence(timeout: 5), "消息操作 offers 查看完整消息", file: file, line: line)
        item.tap()
        XCTAssertTrue(app.navigationBars["完整消息"].waitForExistence(timeout: 5), file: file, line: line)
    }

    func waitForChat(_ title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 8), file: file, line: line)
        XCTAssertTrue(app.textViews["conversation.input"].waitForExistence(timeout: 5), file: file, line: line)
        // A message (one element "<作者>：<正文>", text or cell by its traits) is shown once the
        // history has been read.
        let anyMessage = app.collectionViews["conversation.messages"].descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "：")).firstMatch
        XCTAssertTrue(anyMessage.waitForExistence(timeout: 8), file: file, line: line)
    }

    func sessionCell(_ title: String, in app: XCUIApplication) -> XCUIElement {
        app.tables.cells.containing(.staticText, identifier: title).firstMatch
    }

    /// The menu button on a tab root: the 工作导航 sheet.
    func openWorkMenu(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let menu = app.navigationBars.buttons["shell.menu"]
        XCTAssertTrue(menu.waitForExistence(timeout: 5), file: file, line: line)
        menu.tap()
        XCTAssertTrue(app.navigationBars["工作导航"].waitForExistence(timeout: 5), file: file, line: line)
    }

    /// Opens one row of the work menu (`inbox`, `computers`, `targetSettings`, `usage`, `recent.N`).
    func openWorkPage(_ id: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        openWorkMenu(app, file: file, line: line)
        let row = app.cells["workMenu." + id]
        XCTAssertTrue(row.waitForExistence(timeout: 5), file: file, line: line)
        row.tap()
        assertAbsent(app.navigationBars["工作导航"], file: file, line: line)
    }

    /// Inbox → a pending request of the current connection, then its detail.
    func openPendingFromInbox(_ title: String, in app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        openWorkPage("inbox", in: app, file: file, line: line)
        XCTAssertTrue(app.navigationBars["任务提醒"].waitForExistence(timeout: 5), file: file, line: line)
        let row = app.cells.matching(identifier: "inbox.pending").containing(.staticText, identifier: title).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 8), "Wait for the authoritative pending snapshot", file: file, line: line)
        row.tap()
        XCTAssertTrue(app.navigationBars[title].waitForExistence(timeout: 5), "The reminder opens the chosen request itself", file: file, line: line)
    }

    func goBack(_ app: XCUIApplication, file: StaticString = #filePath, line: UInt = #line) {
        let back = app.navigationBars.buttons["BackButton"].firstMatch
        XCTAssertTrue(back.waitForExistence(timeout: 5), file: file, line: line)
        back.tap()
    }

    // MARK: Bottom tabs

    /// Selects a bottom tab. Like Android's bottom navigation, the tabs show only on a tab's root
    /// page, so this first goes back to the current tab's root; `toRoot` also returns the selected
    /// tab to its root. From iOS 26 the shell draws the tabs, so they are buttons, not `app.tabBars`.
    func selectTab(_ identifier: String, in app: XCUIApplication, toRoot: Bool = false,
                   file: StaticString = #filePath, line: UInt = #line) {
        let tab = app.buttons[identifier]
        returnToTabRoot(app, showing: tab, file: file, line: line)
        tab.tap()
        if toRoot { returnToTabRoot(app, showing: tab, file: file, line: line) }
    }

    private func returnToTabRoot(_ app: XCUIApplication, showing tab: XCUIElement, file: StaticString, line: UInt) {
        let shown = NSPredicate(format: "exists == true AND hittable == true")
        for _ in 0..<6 {
            if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: shown, object: tab)], timeout: 1.5) == .completed { return }
            let back = app.navigationBars.buttons["BackButton"].firstMatch
            guard back.exists else { break }
            back.tap()
        }
        XCTAssertTrue(tab.exists && tab.isHittable, "The bottom tabs show on a tab's root page", file: file, line: line)
    }

    // MARK: Waiting and scrolling

    func assertAbsent(_ element: XCUIElement, timeout: TimeInterval = 5, _ message: String = "",
                      file: StaticString = #filePath, line: UInt = #line) {
        let absent = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [absent], timeout: timeout), .completed, message, file: file, line: line)
    }

    func waitFor(_ element: XCUIElement, _ format: String, _ args: any CVarArg..., timeout: TimeInterval = 5,
                 file: StaticString = #filePath, line: UInt = #line) {
        let expectation = XCTNSPredicateExpectation(predicate: NSPredicate(format: format, argumentArray: args), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [expectation], timeout: timeout), .completed,
                       "\(element) never matched \(format)", file: file, line: line)
    }

    /// Swipes `container` until `element` can be tapped.
    func reveal(_ element: XCUIElement, in container: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(element.waitForExistence(timeout: 5), file: file, line: line)
        for _ in 0..<8 {
            if element.isHittable { return }
            container.swipeUp()
        }
        XCTAssertTrue(element.isHittable, "\(element) must be reachable by scrolling", file: file, line: line)
    }

    /// A text view of the chat whose whole text is `text`.
    func message(_ text: String, in app: XCUIApplication) -> XCUIElement {
        // Each message is one VoiceOver element read as "<作者>：<正文>" (Android `accessibilityText`);
        // its type follows its traits (text, or a cell/button when it can be expanded).
        app.collectionViews["conversation.messages"].descendants(matching: .any).matching(
            NSPredicate(format: "label ENDSWITH %@ OR label CONTAINS %@", "：" + text, "：" + text + "。")).firstMatch
    }
    func message(containing text: String, in app: XCUIApplication) -> XCUIElement {
        app.collectionViews["conversation.messages"].descendants(matching: .any).matching(
            NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", "：", text)).firstMatch
    }

    // MARK: Evidence

    func attachScreenshot(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
    }

    /// Runs the system accessibility audit on the current screen. Every issue fails the test and
    /// is attached with its element, so a real defect is never silently excluded.
    ///
    /// One documented exception: the audit reports the shell's drawn bottom tabs (`tab.*`, iOS 26+)
    /// as only partially supporting Dynamic Type, although their titles and symbols scale and the
    /// bar grows with them (`testBottomTabsGrowWithLargeText`); it accepts only the system tab bar.
    func audit(_ app: XCUIApplication, _ screen: String, file: StaticString = #filePath, line: UInt = #line) throws {
        attachScreenshot(app, screen)
        try app.performAccessibilityAudit { issue in
            if issue.auditType == .dynamicType, issue.compactDescription == "Dynamic Type font sizes are partially unsupported",
               let element = issue.element, element.identifier.hasPrefix("tab.") { return true }
            let detail = XCTAttachment(string: "\(screen)\n\(issue.compactDescription)\n\(issue.detailedDescription)\n"
                                       + (issue.element?.debugDescription ?? "No element"))
            detail.name = "无障碍问题 · " + screen; detail.lifetime = .keepAlways
            self.add(detail)
            return false
        }
    }
}
