import UIKit
import XCTest
@testable import MyCodex

/// Shell routing rules: abandoning work when the user moved, closing pages of another target,
/// landing after a target is chosen, waiting for a running switch, and the list helpers behind
/// workspace focus, de-duplicated computer lists and Cloud error texts.
@MainActor
final class ShellRoutingTests: XCTestCase {
    private final class FollowingPage: UIViewController, ReconnectingPage {}

    private func make(bindingCount: Int = 1, connections: [any ClientConnection]) async throws -> (EnvironmentHarness, AppEnvironment) {
        let harness = try await EnvironmentHarness.make(bindingCount: bindingCount, connections: connections)
        let environment = harness.environment()
        addTeardownBlock {
            await environment.disconnect()
            await harness.cleanup()
        }
        return (harness, environment)
    }

    private func shell(_ environment: AppEnvironment, _ harness: EnvironmentHarness) -> MainTabBarController {
        let shell = MainTabBarController(environment: environment, workTabs: WorkTabMemory(defaults: harness.defaults))
        shell.loadViewIfNeeded()
        return shell
    }

    private func hangingConnection() -> ScriptedConnection {
        ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { try await Task.sleep(for: .seconds(2)) }
            return ScriptedConnection.standard(command)
        }
    }

    // MARK: Bottom tabs

    /// The drawn tabs keep the tab roots' content above them without loading the pages of tabs
    /// that have not been shown yet (办公 still loads its workspaces when first selected).
    func testBottomTabsDoNotLoadUnshownTabPages() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        let shell = shell(environment, harness)
        XCTAssertFalse(try XCTUnwrap(shell.officeRoot).isViewLoaded)
        XCTAssertFalse(try XCTUnwrap(shell.viewControllers?[2] as? UINavigationController).viewControllers[0].isViewLoaded)
        guard #available(iOS 26, *) else { return }
        shell.selectedIndex = 1
        shell.view.layoutIfNeeded()
        let office = try XCTUnwrap(shell.officeRoot)
        office.loadViewIfNeeded()
        shell.viewControllers?[1].view.setNeedsLayout()
        shell.viewControllers?[1].view.layoutIfNeeded()
        XCTAssertGreaterThanOrEqual(office.additionalSafeAreaInsets.bottom, ShellTabBar.contentHeight,
                                    "Once shown, the root keeps its content above the tabs")
    }

    // MARK: Workspace focus

    func testAdjacentWorkspacePrefersNextThenPreviousSurvivor() {
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a", "b", "c"], sourceID: "b", newIDs: ["a", "c"]), "c")
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a", "b", "c"], sourceID: "c", newIDs: ["a", "b"]), "b")
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a", "b", "c", "d"], sourceID: "b", newIDs: ["a", "d"]), "d",
                       "A neighbour removed meanwhile is skipped")
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a", "b"], sourceID: "a", newIDs: ["x", "y"]), "x",
                       "With no survivor the row now at the old position is used")
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a", "b", "c"], sourceID: "c", newIDs: ["x"]), "x")
        XCTAssertEqual(WorkspaceFocus.adjacent(oldIDs: ["a"], sourceID: "z", newIDs: ["a"]), "a", "An unknown source focuses the first row")
        XCTAssertNil(WorkspaceFocus.adjacent(oldIDs: ["a"], sourceID: "a", newIDs: []), "An empty list focuses its status instead")
    }

    // MARK: Computer lists

    func testComputerSectionsDropRepeatedSectionsAndRows() {
        let sections = [
            ComputerSection(id: "status", heading: nil, rows: [ComputerRow(id: "current", kind: .text, title: "当前目标")]),
            ComputerSection(id: "peer/a", heading: "A", rows: [ComputerRow(id: "target/1", kind: .choice, title: "一"),
                                                              ComputerRow(id: "target/1", kind: .choice, title: "一（重复）"),
                                                              ComputerRow(id: "target/2", kind: .choice, title: "二")]),
            ComputerSection(id: "peer/b", heading: "B", rows: [ComputerRow(id: "target/2", kind: .choice, title: "二（另一台）"),
                                                              ComputerRow(id: "target/3", kind: .choice, title: "三")]),
            ComputerSection(id: "peer/a", heading: "A（重复）", rows: [ComputerRow(id: "target/4", kind: .choice, title: "四")]),
        ]
        let unique = ComputerSection.unique(sections)
        XCTAssertEqual(unique.map(\.id), ["status", "peer/a", "peer/b"])
        XCTAssertEqual(unique.flatMap(\.rows).map(\.id), ["current", "target/1", "target/2", "target/3"])
        XCTAssertEqual(unique[1].rows.first?.title, "一", "The first occurrence wins")
    }

    func testUniquedKeepsFirstElementPerKeyInOrder() {
        let values = [("a", 1), ("b", 2), ("a", 3), ("c", 4), ("b", 5)]
        XCTAssertEqual(values.uniqued(by: \.0).map(\.1), [1, 2, 4])
        XCTAssertEqual([Int]().uniqued(by: { $0 }), [])
    }

    // MARK: Error texts

    func testCloudErrorTextKeepsNetworkWordingLikeAndroid() {
        XCTAssertEqual(CloudErrorText.describe(CloudError.network), "无法访问云服务，请检查网络并重试。")
        XCTAssertEqual(CloudErrorText.describe(URLError(.notConnectedToInternet)), "无法访问云服务，请检查网络并重试。")
        XCTAssertEqual(CloudErrorText.describe(CloudError.network, network: "无法刷新电脑列表，请检查网络。"), "无法刷新电脑列表，请检查网络。")
        XCTAssertEqual(CloudErrorText.describe(CloudError(status: 403, code: "forbidden")),
                       "当前操作未获授权。请在“我的电脑”查看配对状态，并确认电脑已开放这个目标。")
        XCTAssertEqual(CloudErrorText.describe(CloudError(status: 429, code: "rate_limited"), network: "无法刷新电脑列表，请检查网络。"),
                       "请求过于频繁，请稍后再试。")
    }

    // MARK: Work tab memory

    func testWorkTabIsRememberedPerTarget() {
        let suite = "com.mycodex.mobile.tests.shell." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let memory = WorkTabMemory(defaults: defaults)
        let first = BindingID(tenantId: TestIDs.make(), hostId: TestIDs.make(), deviceId: TestIDs.make())
        let second = BindingID(tenantId: first.tenantId, hostId: TestIDs.make(), deviceId: first.deviceId)
        XCTAssertNil(memory.tab(for: first))
        memory.remember(1, for: first)
        memory.remember(0, for: second)
        memory.remember(2, for: second)
        XCTAssertEqual(memory.tab(for: first), 1)
        XCTAssertEqual(memory.tab(for: second), 0, "The profile tab is not a work tab")
        XCTAssertFalse(defaults.dictionaryRepresentation().keys.contains { $0.contains(first.hostId) }, "Keys hold only the binding hash")
    }

    // MARK: Pages

    func testPagesFollowAReconnectOnlyWhenEachAdoptsItOrHoldsNoConnection() async throws {
        let (_, environment) = try await make(bindingCount: 0, connections: [])
        XCTAssertTrue(ShellPages.followReconnect([UIViewController]()))
        XCTAssertTrue(ShellPages.followReconnect([FollowingPage(), InboxViewController(environment: environment),
                                                  MyComputersViewController(environment: environment, initialComputer: nil)]))
        XCTAssertFalse(ShellPages.followReconnect([FollowingPage(), UIViewController()]))
    }

    func testFirstPageOfAnotherTargetIgnoresTheRootAndUnboundPages() {
        let a = BindingID(tenantId: "t", hostId: "a", deviceId: "d"), b = BindingID(tenantId: "t", hostId: "b", deviceId: "d")
        let root = UIViewController(), first = UIViewController(), free = UIViewController(), second = UIViewController()
        let targets: [ObjectIdentifier: BindingID] = [ObjectIdentifier(root): b, ObjectIdentifier(first): a, ObjectIdentifier(second): b]
        let stack = [root, first, free, second]
        let lookup: (UIViewController) -> BindingID? = { targets[ObjectIdentifier($0)] }
        XCTAssertEqual(ShellPages.firstPageOfOtherTarget(in: stack, current: a, target: lookup), 3)
        XCTAssertEqual(ShellPages.firstPageOfOtherTarget(in: stack, current: b, target: lookup), 1)
        XCTAssertEqual(ShellPages.firstPageOfOtherTarget(in: stack, current: nil, target: lookup), 1)
        XCTAssertNil(ShellPages.firstPageOfOtherTarget(in: [root, free], current: a, target: lookup))
    }

    // MARK: Shell

    func testRouteChangesWhenTheUserMovesOrTheTargetChanges() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let shell = shell(environment, harness)
        let start = shell.route
        let page = UIViewController()
        shell.currentNavigation?.pushViewController(page, animated: false)
        XCTAssertNotEqual(shell.location, start.location, "A pushed page is a new location")
        shell.currentNavigation?.setViewControllers(Array(shell.currentNavigation?.viewControllers.prefix(1) ?? []), animated: false)
        XCTAssertEqual(shell.route, start)
        shell.selectedIndex = 2
        XCTAssertNotEqual(shell.location, start.location, "Another tab is a new location")
        shell.selectedIndex = 0
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        XCTAssertEqual(shell.location, start.location)
        XCTAssertNotEqual(shell.route, start, "Another target is a new route")
    }

    func testSwitchClosesPagesOfThePreviousTargetAfterItCommits() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), hangingConnection(), ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let first = try XCTUnwrap(environment.binding)
        let shell = shell(environment, harness)
        let profile = try XCTUnwrap(shell.viewControllers?[2] as? UINavigationController)
        let settings = UIViewController(), detail = UIViewController()
        shell.bind(settings, to: first.id)
        profile.pushViewController(settings, animated: false)
        profile.pushViewController(detail, animated: false)

        let switching = Task { await environment.connect(to: harness.cloud.target()) }
        await waitUntil { environment.switching }
        XCTAssertEqual(profile.viewControllers.count, 3, "Pages wait while the switch runs")
        environment.cancelSwitch()
        _ = await switching.value
        XCTAssertEqual(profile.viewControllers.count, 3, "A cancelled switch keeps the target's pages")

        await waitUntil { environment.isReady }
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        XCTAssertEqual(profile.viewControllers.count, 1, "The page of the old target and pages above it close")
    }

    func testAReminderOpensFromAPageThatClosesWithItsTarget() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let shell = shell(environment, harness)
        shell.open(.usage)
        XCTAssertEqual(shell.currentNavigation?.viewControllers.count, 2)
        let target = harness.cloud.target()
        harness.cloud.http.respond { request, _ in
            request.url?.path == "/v2/targets" ? Self.targets(target) : (404, Data())
        }
        shell.openNotice(CloudNotice(eventId: "e", targetId: target.id, sessionId: "s", mode: "office", kind: "completed"))
        await waitUntil("The reminder's tab opens") { shell.selectedIndex == 1 }
        XCTAssertEqual(environment.binding?.hostId, target.id)
    }

    func testAReminderTappedDuringASwitchOpensAfterThePreviousPagesClosed() async throws {
        let slow = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { try await Task.sleep(for: .milliseconds(300)) }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(connections: [ScriptedConnection(), slow])
        await environment.start()
        await waitUntil { environment.isReady }
        let shell = shell(environment, harness)
        shell.open(.usage)
        let target = harness.cloud.target()
        harness.cloud.http.respond { request, _ in
            request.url?.path == "/v2/targets" ? Self.targets(target) : (404, Data())
        }
        let switching = Task { await environment.connect(to: target) }
        await waitUntil { environment.switching }
        shell.openNotice(CloudNotice(eventId: "e", targetId: target.id, sessionId: "s", mode: "office", kind: "completed"))
        _ = await switching.value
        await waitUntil("The reminder's tab opens") { shell.selectedIndex == 1 }
    }

    private nonisolated static func targets(_ target: CloudTarget) -> (Int, Data) {
        ScriptedCloudHTTP.json(.object(["targets": .array([.object([
            "id": .string(target.id), "hostDeviceId": .string(target.computerId), "computerName": .string(target.computer), "name": .string(target.name),
            "grant": .string("approved"), "signingKey": .string(target.signingKey), "agreementKey": .string(target.agreementKey),
            "protocolVersion": .int(2), "bindingVersion": .int(1)])])]))
    }

    func testSameTargetPagesStayAcrossAReconnect() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let binding = try XCTUnwrap(environment.binding)
        let shell = shell(environment, harness)
        let profile = try XCTUnwrap(shell.viewControllers?[2] as? UINavigationController)
        let page = FollowingPage()
        shell.bind(page, to: binding.id)
        profile.pushViewController(page, animated: false)
        let generation = environment.generation
        environment.retry()
        await waitUntil { environment.isReady && environment.generation != generation }
        XCTAssertEqual(profile.viewControllers.last, page)
    }

    func testChoosingATargetInMyComputersOpensItsLastWorkTab() async throws {
        let (harness, environment) = try await make(bindingCount: 0, connections: [ScriptedConnection()])
        await environment.start()
        let shell = shell(environment, harness)
        let coding = try XCTUnwrap(shell.currentNavigation)
        let computers = MyComputersViewController(environment: environment, initialComputer: nil)
        coding.pushViewController(computers, animated: false)
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        let binding = try XCTUnwrap(environment.binding)
        WorkTabMemory(defaults: harness.defaults).remember(1, for: binding.id)

        shell.landAfterSelection(previous: nil, leaving: computers, in: coding)
        XCTAssertFalse(coding.viewControllers.contains(computers), "My Computers closes")
        XCTAssertEqual(shell.selectedIndex, 1, "The target's last work tab opens")
    }

    func testANewTargetWithoutSavedLocationOpensItsRecentConversation() async throws {
        let (harness, environment) = try await make(bindingCount: 0, connections: [ScriptedConnection()])
        await environment.start()
        let shell = shell(environment, harness)
        let coding = try XCTUnwrap(shell.currentNavigation)
        let computers = MyComputersViewController(environment: environment, initialComputer: nil)
        coding.pushViewController(computers, animated: false)
        let target = harness.cloud.target()
        environment.recents.record(RecentSession(target: target.id, targetName: target.label, mode: RemoteMode.office.rawValue,
                                                 workspace: nil, workspaceName: nil, session: "session", title: "合成会话"),
                                   account: harness.account)
        let failure = await environment.connect(to: target)
        XCTAssertNil(failure)

        shell.landAfterSelection(previous: nil, leaving: computers, in: coding)
        XCTAssertFalse(coding.viewControllers.contains(computers))
        XCTAssertEqual(shell.selectedIndex, 0, "Without a remembered tab the coding tab opens first")
        await waitUntil("The recent conversation's tab opens") { shell.selectedIndex == 1 }
    }

    func testSwitchSettledWaitsForARunningSwitch() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), hangingConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        await environment.switchSettled()   // Nothing running: returns at once.
        let switching = Task { await environment.connect(to: harness.cloud.target()) }
        await waitUntil { environment.switching }
        final class Flag { var settled = false }
        let flag = Flag()
        let waiter = Task { await environment.switchSettled(); flag.settled = true }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(flag.settled, "The wait lasts while the switch runs")
        environment.cancelSwitch()
        await waiter.value
        XCTAssertTrue(flag.settled)
        XCTAssertFalse(environment.switching)
        _ = await switching.value
    }

    /// The menu arrow is an image inside the target's text: it has the text's colour in both
    /// appearances, and grey while a sheet dims the bar.
    func testTargetMenuArrowHasTheTextColour() async throws {
        let (_, environment) = try await make(connections: [])
        for style in [UIUserInterfaceStyle.light, .dark] {
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 300, height: 80))
            window.overrideUserInterfaceStyle = style
            let button = TargetTitleButton(environment: environment, pageTitle: "编程", announcesTitle: false)
            button.frame = window.bounds
            window.addSubview(button)
            window.isHidden = false
            defer { window.isHidden = true }
            for mode in [UIView.TintAdjustmentMode.normal, .dimmed] {
                button.tintAdjustmentMode = mode
                window.layoutIfNeeded()
                let label = try XCTUnwrap(targetLabel(in: button))
                let expected: UIColor = button.tintColor.resolvedColor(with: button.traitCollection)
                XCTAssertEqual(try rightmostInk(of: label), rgb(expected), "\(style.rawValue) \(mode.rawValue)")
            }
        }
    }
    private func targetLabel(in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.attributedText?.string.contains("\u{FFFC}") == true { return label }
        return view.subviews.lazy.compactMap { self.targetLabel(in: $0) }.first
    }
    private func rgb(_ colour: UIColor) -> [Int] {
        var (r, g, b, a): (CGFloat, CGFloat, CGFloat, CGFloat) = (0, 0, 0, 0)
        colour.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b].map { Int(($0 * 10).rounded()) }
    }
    /// The colour of the most opaque pixel in the last few inked columns, where the arrow is.
    private func rightmostInk(of label: UILabel) throws -> [Int] {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3; format.opaque = false; format.preferredRange = .standard
        label.setNeedsDisplay(); label.layer.displayIfNeeded()
        let image = try XCTUnwrap(UIGraphicsImageRenderer(bounds: label.bounds, format: format).image { label.layer.render(in: $0.cgContext) }.cgImage)
        let width = image.width, height = image.height
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let context = try XCTUnwrap(CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                              space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        func alpha(_ x: Int, _ y: Int) -> Int { Int(pixels[(y * width + x) * 4 + 3]) }
        let last = try XCTUnwrap((0..<width).last { x in (0..<height).contains { alpha(x, $0) > 128 } })
        var best = (alpha: 0, index: 0)
        for x in max(0, last - 12)...last { for y in 0..<height where alpha(x, y) > best.alpha { best = (alpha(x, y), (y * width + x) * 4) } }
        return (0..<3).map { Int((Double(pixels[best.index + $0]) / Double(best.alpha) * 10).rounded()) }
    }

    /// Android's top bar names `currentDevice`, the committed target, until a switch completes.
    func testTargetTitleKeepsTheCurrentTargetWhileSwitching() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), hangingConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let current = try XCTUnwrap(environment.binding)
        let button = TargetTitleButton(environment: environment, pageTitle: "编程", announcesTitle: false)
        let switching = Task { await environment.connect(to: harness.cloud.target(computerName: "另一台电脑", name: "新目标")) }
        await waitUntil { environment.switching }
        XCTAssertNotEqual(environment.switchingTargetName, current.displayName)
        XCTAssertEqual(button.targetName, current.displayName)
        XCTAssertEqual(button.accessibilityLabel, "目标：" + current.displayName)
        XCTAssertEqual(button.accessibilityHint, "切换目标")
        // Below a tab root the title names the page, then the target.
        let page = TargetTitleButton(environment: environment, pageTitle: "surge配置", announcesTitle: true)
        XCTAssertEqual(page.accessibilityLabel, "surge配置，" + current.displayName)
        XCTAssertEqual(page.accessibilityHint, "切换目标")
        environment.cancelSwitch()
        _ = await switching.value
        XCTAssertEqual(button.targetName, current.displayName)
    }

    // MARK: Task reminders

    func testInboxPendingEmptyTextMatchesAndroid() {
        XCTAssertEqual(InboxViewController.emptyPendingText(hasTarget: false, connected: false, confirmed: false), "尚未选择目标，没有可显示的待处理请求。")
        XCTAssertEqual(InboxViewController.emptyPendingText(hasTarget: true, connected: false, confirmed: true), "目标未连接，暂时无法确认待处理请求。")
        XCTAssertEqual(InboxViewController.emptyPendingText(hasTarget: true, connected: true, confirmed: false), "尚未确认当前目标的待处理请求。")
        XCTAssertEqual(InboxViewController.emptyPendingText(hasTarget: true, connected: true, confirmed: true), "当前连接暂无待处理请求")
    }

    func testInboxEmptyPendingTextFollowsTheConnection() async throws {
        let (_, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection()])
        let inbox = InboxViewController(environment: environment)
        inbox.loadViewIfNeeded()
        XCTAssertEqual(text(in: inbox.tableView, id: "inbox.pendingEmpty"), "尚未选择目标，没有可显示的待处理请求。",
                       "Before the saved target is read there is no current target")
        await environment.start()
        await waitUntil { environment.isReady && environment.pendingInteractions.count == 0 }
        await waitUntil("The connected target's empty list is confirmed") {
            text(in: inbox.tableView, id: "inbox.pendingEmpty") == "当前连接暂无待处理请求"
        }
        environment.enterBackground()
        XCTAssertEqual(text(in: inbox.tableView, id: "inbox.pendingEmpty"), "目标未连接，暂时无法确认待处理请求。")
    }

    /// The reminders are read again by themselves; only after a failure is there a row to do it by hand.
    func testInboxRefreshesItselfAndOffersAReloadOnlyAfterAFailure() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        await environment.start()
        let path = "/v2/notifications"
        func answer(_ events: [String]?) {
            let rows = events.map { $0.map { JSONValue.object(["eventId": .string($0), "targetId": .string("t"), "sessionId": .string("s"),
                "kind": .string("completed"), "mode": .string("coding"), "occurredAt": .string("")]) } }
            harness.cloud.http.respond { request, _ in
                if request.url?.path == "/v2/targets" { return ScriptedCloudHTTP.json(.object(["targets": .array([])])) }
                guard request.url?.path == path, let rows else { return (503, Data()) }
                return ScriptedCloudHTTP.json(.object(["events": .array(rows), "nextBefore": .int(0)]))
            }
        }
        answer(["first"])
        let inbox = InboxViewController(environment: environment)
        inbox.loadViewIfNeeded()
        await waitUntil { content(in: inbox.tableView, id: "inbox.notice.first") != nil }
        XCTAssertNil(content(in: inbox.tableView, id: "inbox.reload"))

        answer(["second", "first"])
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        await waitUntil("A new reminder") { content(in: inbox.tableView, id: "inbox.notice.second") != nil }

        answer(nil)
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        await waitUntil("A failed read") { text(in: inbox.tableView, id: "inbox.reload") == "重新加载" }
        XCTAssertNotNil(content(in: inbox.tableView, id: "inbox.notice.second"), "What was read before stays")

        answer(["second", "first"])
        inbox.refreshControl?.sendActions(for: .valueChanged)
        await waitUntil("Read again") { content(in: inbox.tableView, id: "inbox.reload") == nil }
        XCTAssertNil(content(in: inbox.tableView, id: "inbox.error"))
        await waitUntil { inbox.refreshControl?.isRefreshing == false }
    }

    /// A refresh nobody asked for keeps the older reminders being read, and one that arrives during
    /// a read is not lost.
    func testInboxRefreshKeepsOlderRemindersAndCatchesOneArrivingWhileReading() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        await environment.start()
        let target = TestIDs.make()
        let page: @Sendable (ClosedRange<Int>, Int64) -> (Int, Data) = { events, next in
            ScriptedCloudHTTP.json(.object(["nextBefore": .int(next), "events": .array(events.reversed().map {
                .object(["eventId": .string("e\($0)"), "targetId": .string(target), "sessionId": .string("s"),
                         "kind": .string("completed"), "mode": .string("coding"), "occurredAt": .string("")]) })]))
        }
        func answer(grant: String = "approved", _ newest: @escaping @Sendable () async -> (Int, Data)) {
            let targets = JSONValue.object(["targets": .array([.object([
                "id": .string(target), "hostDeviceId": .string(TestIDs.make()), "computerName": .string("合成电脑"), "name": .string("Windows"),
                "grant": .string(grant), "signingKey": .string("signing"), "agreementKey": .string("agreement")])])])
            harness.cloud.http.respond { request, _ in
                if request.url?.path == "/v2/targets" { return ScriptedCloudHTTP.json(targets) }
                guard request.url?.path == "/v2/notifications" else { return (503, Data()) }
                return request.url?.query == "before=3" ? page(1...2, 0) : await newest()
            }
        }
        answer { page(3...4, 3) }
        let inbox = InboxViewController(environment: environment)
        inbox.loadViewIfNeeded()
        func shown() -> [String] {
            cells(in: inbox.tableView).compactMap(\.accessibilityIdentifier).filter { $0.hasPrefix("inbox.notice.") }.map { String($0.dropFirst(13)) }
        }
        await waitUntil { shown() == ["e4", "e3"] }
        XCTAssertEqual(cells(in: inbox.tableView).last?.accessibilityIdentifier, "inbox.older")
        let last = inbox.tableView.numberOfSections - 1
        inbox.tableView(inbox.tableView, didSelectRowAt: IndexPath(row: inbox.tableView.numberOfRows(inSection: last) - 1, section: last))
        await waitUntil { shown() == ["e4", "e3", "e2", "e1"] }

        // The read under way answers without e6, which arrives meanwhile.
        let gate = AsyncStream<Void>.makeStream()
        answer { for await _ in gate.stream { break }; return page(4...5, 4) }
        let before = harness.cloud.http.requests("GET", "/v2/notifications").count
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        await waitUntil { harness.cloud.http.requests("GET", "/v2/notifications").count == before + 1 }
        answer { page(5...6, 5) }
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        gate.continuation.yield(); gate.continuation.finish()
        await waitUntil { shown() == ["e6", "e5", "e4", "e3", "e2", "e1"] }
        XCTAssertNil(content(in: inbox.tableView, id: "inbox.older"), "Everything older is already here")

        // Cloud leaves out a target that is no longer shared, so its older reminders go as well.
        answer(grant: "revoked") { page(6...7, 6) }
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        await waitUntil { shown() == ["e7", "e6"] }

        // Too many new ones to meet the old list: it starts over instead of hiding the gap.
        answer { page(8...9, 8) }
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        await waitUntil { shown() == ["e9", "e8"] }
        XCTAssertNotNil(content(in: inbox.tableView, id: "inbox.older"))
    }

    /// Android's pending rows name the target; a conversation this phone opened recently adds its title.
    func testInboxPendingRowsNameTheKnownConversation() async throws {
        let approval: JSONValue = .object(["eventType": .string("approval.requested"), "payload": .object([
            "requestId": .string("approval-1"), "sessionId": .string("session-1"), "title": .string("审批请求")])])
        let connection = ScriptedConnection { command in
            guard command.type == "interaction.pending.list" else { return ScriptedConnection.standard(command) }
            return RemoteEvent(requestId: command.requestID, eventType: "interaction.pending.list.result", payload: .object(["events": .array([approval])]))
        }
        let (harness, environment) = try await make(bindingCount: 1, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady && environment.pendingInteractions.count == 1 }
        let binding = try XCTUnwrap(environment.binding)
        environment.recents.record(RecentSession(target: binding.hostId, targetName: binding.displayName, mode: RemoteMode.coding.rawValue,
                                                 workspace: "w", workspaceName: "合成项目", session: "session-1", title: "合成会话"),
                                   account: harness.account)
        let inbox = InboxViewController(environment: environment)
        inbox.loadViewIfNeeded()
        let row = try XCTUnwrap(content(in: inbox.tableView, id: "inbox.pending"))
        XCTAssertEqual(row.text, "审批请求")
        XCTAssertEqual(row.secondaryText, binding.displayName + " · 合成会话")
    }

    // MARK: My Computers

    func testInvitationSheetUsesMembershipReasonAndClearsItOnRenewal() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let incoming = Self.peer(state: "incoming", request: "request-1")
        harness.cloud.http.respond { request, _ in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v2/peers"): ScriptedCloudHTTP.json(.object(["peers": .array([Self.peerJSON(incoming, request: incoming.request)])]))
            case ("GET", "/v2/account"): (200, Data(#"{"email":"a@example.test","membership":{"active":false,"enforcementEnabled":true}}"#.utf8))
            case ("POST", _): (403, Data(#"{"error":"membership_required"}"#.utf8))
            default: (404, Data())
            }
        }
        let shell = shell(environment, harness)
        let host = try SceneWindow(shell)
        defer { host.close() }
        func sheet() -> ComputerInvitationViewController? {
            (shell.presentedViewController as? UINavigationController)?.topViewController as? ComputerInvitationViewController
        }
        func find(_ id: String, _ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == id { return view }
            for child in view.subviews { if let match = find(id, child) { return match } }
            return nil
        }
        await waitUntil { sheet()?.viewIfLoaded?.window != nil && environment.membershipNotice != nil }
        let invitation = try XCTUnwrap(sheet())
        let allow = try XCTUnwrap(find("invitation.allow", invitation.view) as? UIButton)
        let message = try XCTUnwrap(find("invitation.error", invitation.view) as? UILabel)
        allow.sendActions(for: .primaryActionTriggered)
        await waitUntil { !message.isHidden && message.text?.contains("未开通") == true }
        XCTAssertTrue(allow.isEnabled)
        harness.cloud.http.respond { _, _ in (200, Data(#"{"email":"a@example.test","membership":{"active":true,"enforcementEnabled":true}}"#.utf8)) }
        _ = try await environment.accountInfo()
        XCTAssertTrue(message.isHidden)
        XCTAssertEqual(harness.cloud.http.requests("POST", "/v2/peers/" + incoming.id).count, 1)
    }

    func testMyComputersKeepsExpiredReasonAfterAcceptAndDoesNotReplayIt() async throws {
        let (harness, environment) = try await make(bindingCount: 0, connections: [])
        await environment.start()
        let incoming = Self.peer(state: "incoming", request: "request-1")
        harness.cloud.http.respond { request, attempt in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/v2/peers"): ScriptedCloudHTTP.json(.object(["peers": .array([Self.peerJSON(incoming, request: incoming.request)])]))
            case ("GET", "/v2/targets"): ScriptedCloudHTTP.json(.object(["targets": .array([])]))
            case ("GET", "/v2/account") where attempt == 0:
                (200, Data(#"{"email":"a@example.test","membership":{"active":false,"enforcementEnabled":true,"expiresAt":"2026-01-01T00:00:00Z"}}"#.utf8))
            case ("GET", "/v2/account"): (200, Data(#"{"email":"a@example.test","membership":{"active":true,"enforcementEnabled":true}}"#.utf8))
            case ("POST", _): (403, Data(#"{"error":"membership_required"}"#.utf8))
            default: (404, Data())
            }
        }
        let shell = shell(environment, harness)
        let host = try SceneWindow(shell)
        defer { host.close() }
        await waitUntil { shell.currentNavigation?.topViewController is MyComputersViewController && environment.membershipNotice != nil }
        let page = try XCTUnwrap(shell.currentNavigation?.topViewController as? MyComputersViewController)
        func accept() -> UIButton? {
            page.tableView.visibleCells.compactMap { ($0 as? ComputerButtonCell)?.button }
                .first { $0.accessibilityIdentifier == "computers." + incoming.id + "/pair" }
        }
        func message() -> String? {
            let row = page.tableView.visibleCells.first { $0.accessibilityIdentifier == "computers.message" }
            return (row?.contentConfiguration as? UIListContentConfiguration)?.text
        }
        await waitUntil { accept() != nil && message()?.contains("已到期") == true }
        try XCTUnwrap(accept()).sendActions(for: .primaryActionTriggered)
        let path = "/v2/peers/" + incoming.id
        await waitUntil { harness.cloud.http.requests("POST", path).count == 1 && accept()?.isEnabled == true && message()?.contains("已到期") == true }
        _ = try await environment.accountInfo()
        await waitUntil { message() == nil }
        XCTAssertEqual(harness.cloud.http.requests("POST", path).count, 1)
        XCTAssertNil(environment.binding)
    }

    func testMyComputersSaysItIsReadingTheListUntilTheFirstReply() async throws {
        let (harness, environment) = try await make(connections: [])
        harness.cloud.http.respond { request, _ in
            switch request.url?.path {
            case "/v2/peers": ScriptedCloudHTTP.json(.object(["peers": .array([])]))
            case "/v2/targets": ScriptedCloudHTTP.json(.object(["targets": .array([])]))
            default: (404, Data())
            }
        }
        let computers = MyComputersViewController(environment: environment, initialComputer: nil)
        computers.loadViewIfNeeded()
        XCTAssertEqual(text(in: computers.tableView, id: "computers.current"), "当前尚未选择目标。")
        XCTAssertEqual(text(in: computers.tableView, id: "computers.loading"), "正在读取电脑列表…")
        XCTAssertTrue(cells(in: computers.tableView).contains { $0 is ComputerProgressCell }, "Android shows a progress bar with it")
        XCTAssertNil(text(in: computers.tableView, id: "computers.empty"))

        // Reading the list (here: through a revocation of a computer that is gone) replaces it.
        computers.revoke(PendingRemoval(Self.peer(request: "request-1")))
        await waitUntil { self.text(in: computers.tableView, id: "computers.empty") == "请在电脑上打开 MyCodex，并登录同一账号。" }
        XCTAssertNil(text(in: computers.tableView, id: "computers.loading"))
        XCTAssertFalse(cells(in: computers.tableView).contains { $0 is ComputerProgressCell })
    }

    /// Android re-reads the computers before revoking: a pairing that changed since the
    /// confirmation opened is not revoked, and the page says why.
    func testRevokeActsOnlyOnThePairingStateTheConfirmationShowed() async throws {
        let (harness, environment) = try await make(connections: [])
        let shown = Self.peer(request: "request-1")
        final class Directory: @unchecked Sendable { var request = "request-2" }
        let directory = Directory()
        harness.cloud.http.respond { request, _ in
            switch (request.httpMethod ?? "GET", request.url?.path) {
            case ("GET", "/v2/peers"): ScriptedCloudHTTP.json(.object(["peers": .array([Self.peerJSON(shown, request: directory.request)])]))
            case ("GET", "/v2/targets"): ScriptedCloudHTTP.json(.object(["targets": .array([])]))
            case ("POST", _): (204, Data())
            default: (404, Data())
            }
        }
        let computers = MyComputersViewController(environment: environment, initialComputer: nil)
        computers.loadViewIfNeeded()
        computers.revoke(PendingRemoval(shown))
        let changed = shown.label + " 的配对状态已变化，请确认后重新操作。"
        await waitUntil { self.text(in: computers.tableView, id: "computers.message") == changed }
        XCTAssertTrue(harness.cloud.http.requests("POST", "/v2/peers/" + shown.id).isEmpty, "A changed pairing is not revoked")

        directory.request = "request-1"
        computers.revoke(PendingRemoval(shown))
        await waitUntil { harness.cloud.http.requests("POST", "/v2/peers/" + shown.id).count == 1 }
        let sent = try XCTUnwrap(harness.cloud.http.requests("POST", "/v2/peers/" + shown.id).first)
        XCTAssertEqual(sent.jsonBody["action"].stringValue, "revoke")
        XCTAssertEqual(sent.jsonBody["requestId"].stringValue, "request-1")
        await waitUntil("The revocation clears the earlier message") { self.text(in: computers.tableView, id: "computers.message") != changed }
    }

    /// Android `LaunchedEffect(removal, peers)`: a poll that shows the pairing changed closes the
    /// open confirmation, which was about the old state, and says so; nothing is revoked.
    func testAPollShowingAChangedPairingClosesTheOpenRevokeConfirmation() async throws {
        let (harness, environment) = try await make(connections: [])
        await environment.start()
        XCTAssertTrue(environment.signedIn)
        let shown = Self.peer(request: "request-1")
        final class Directory: @unchecked Sendable { var request = "request-1" }
        let directory = Directory()
        harness.cloud.http.respond { request, _ in
            switch (request.httpMethod ?? "GET", request.url?.path) {
            case ("GET", "/v2/peers"): ScriptedCloudHTTP.json(.object(["peers": .array([Self.peerJSON(shown, request: directory.request)])]))
            case ("GET", "/v2/targets"): ScriptedCloudHTTP.json(.object(["targets": .array([])]))
            case ("POST", _): (204, Data())
            default: (404, Data())
            }
        }
        let computers = MyComputersViewController(environment: environment, initialComputer: nil)
        computers.pollInterval = .milliseconds(20)
        let host = try SceneWindow(UINavigationController(rootViewController: computers))
        defer { host.close() }
        // The page is on screen, so its own cells are read rather than dequeued here.
        let revokeID = "computers.\(shown.id)/revoke"
        func revokeCell() -> ComputerButtonCell? {
            computers.tableView.visibleCells.compactMap { $0 as? ComputerButtonCell }.first { $0.button.accessibilityIdentifier == revokeID }
        }
        await waitUntil("The first poll lists the computer") { revokeCell() != nil }
        try XCTUnwrap(revokeCell()).button.sendActions(for: .primaryActionTriggered)
        await waitUntil("The confirmation opens") {
            computers.presentedViewController is UIAlertController && computers.navigationController?.transitionCoordinator == nil
        }
        XCTAssertEqual(computers.presentedViewController?.title, "解除配对？")

        directory.request = "request-2"
        await waitUntil("The next poll closes the confirmation") { computers.presentedViewController == nil }
        let changed = shown.label + " 的配对状态已变化，请确认后重新操作。"
        await waitUntil("The page says why") {
            computers.tableView.visibleCells.contains {
                $0.accessibilityIdentifier == "computers.message" && ($0.contentConfiguration as? UIListContentConfiguration)?.text == changed
            }
        }
        XCTAssertTrue(harness.cloud.http.requests("POST", "/v2/peers/" + shown.id).isEmpty, "Nothing is revoked")
    }

    func testPendingRemovalMatchesOnlyTheSameRevocablePairingState() {
        let peer = Self.peer(request: "request-1")
        let pending = PendingRemoval(peer)
        XCTAssertEqual(pending.changedText, peer.label + " 的配对状态已变化，请确认后重新操作。")
        XCTAssertEqual([peer].currentRemoval(pending), peer)
        XCTAssertNil([Self.peer(request: "request-2")].currentRemoval(pending), "Re-invited")
        XCTAssertNil([Self.peer(state: "revoked", request: "request-1")].currentRemoval(pending), "Removed")
        XCTAssertNil([Self.peer(state: "incoming", request: "request-1")].currentRemoval(pending), "Accepted or re-invited")
        XCTAssertNil([CloudPeer]().currentRemoval(pending), "Gone")
    }

    private static let peerID = TestIDs.make()
    private static func peer(state: String = "approved", request: String) -> CloudPeer {
        CloudPeer(id: peerID, name: "合成电脑", state: state, request: request, signingKey: "c2lnbmluZw", agreementKey: "YWdyZWVtZW50",
                  online: true, hasLegacyAccess: false)
    }
    nonisolated private static func peerJSON(_ peer: CloudPeer, request: String) -> JSONValue {
        .object(["device": .object(["id": .string(peer.id), "name": .string(peer.name), "signingKey": .string(peer.signingKey),
                                    "agreementKey": .string(peer.agreementKey)]),
                 "state": .string(peer.state), "requestId": .string(request), "online": .bool(peer.online)])
    }

    // MARK: Table helpers

    private func cells(in table: UITableView) -> [UITableViewCell] {
        guard let source = table.dataSource else { return [] }
        return (0..<table.numberOfSections).flatMap { section in
            (0..<table.numberOfRows(inSection: section)).map { source.tableView(table, cellForRowAt: IndexPath(row: $0, section: section)) }
        }
    }
    /// The text of the row with this identifier, or nil when the row is not shown.
    private func text(in table: UITableView, id: String) -> String? { content(in: table, id: id)?.text }
    private func content(in table: UITableView, id: String) -> UIListContentConfiguration? {
        cells(in: table).first { $0.accessibilityIdentifier == id }?.contentConfiguration as? UIListContentConfiguration
    }
}

/// A window on the test host's scene, so pages appear (and poll) and can present dialogs.
@MainActor
private final class SceneWindow {
    let root: UIViewController
    private let window: UIWindow
    private let previous: UIWindow?
    init(_ root: UIViewController) throws {
        self.root = root
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        previous = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = root; window.makeKeyAndVisible()
        root.view.layoutIfNeeded()
    }
    func close() {
        root.presentedViewController?.dismiss(animated: false)
        window.isHidden = true; window.rootViewController = nil
        previous?.makeKey()
    }
}
