import UIKit
import XCTest
@testable import MyCodex

/// The 编程/办公 roots and their dialogs, checked against Android `MainTabContent`,
/// `OfficeSessionRootPage` and the delete and rename dialogs of `CodingScreens.kt`.
@MainActor
final class WorkListParityTests: XCTestCase {
    // MARK: Root hint

    func testRootHintShowsOnlyTheSelectionStatusOrAndroidTexts() {
        let start = "点顶部的「选择目标」开始使用。", offline = "目标尚未连接。"
        XCTAssertEqual(WorkRootHint.text(hasTarget: false, ready: false, switching: false, stateText: "请选择目标"), start)
        XCTAssertEqual(WorkRootHint.text(hasTarget: false, ready: false, switching: false, stateText: "准备连接"), start)
        let failed = "无法连接 合成目标。请检查电脑是否在线、目标是否可用，以及手机的网络连接。当前尚未选择目标。"
        XCTAssertEqual(WorkRootHint.text(hasTarget: false, ready: false, switching: false, stateText: failed), failed,
                       "A failed switch keeps its explanation, like Android's selection status")
        // Ordinary connection progress is not shown; Android says only that the target is not connected.
        for state in ["准备连接", "正在连接", "正在请求电脑打开目标", "正在建立安全连接", "正在恢复目标状态",
                      "已断开", "后台已断开，电脑上的任务继续执行", "目标尚未连接。 正在等待重连。"] {
            XCTAssertEqual(WorkRootHint.text(hasTarget: true, ready: false, switching: false, stateText: state), offline, state)
        }
        for state in ["正在连接 合成目标…", "已建立安全连接，正在读取 合成目标 的工作区…"] {
            XCTAssertEqual(WorkRootHint.text(hasTarget: true, ready: false, switching: true, stateText: state), state)
        }
        let cancelled = "已取消切换。正在恢复 合成目标 的连接…"
        XCTAssertEqual(WorkRootHint.text(hasTarget: true, ready: false, switching: false, stateText: cancelled), cancelled)
        XCTAssertNil(WorkRootHint.text(hasTarget: true, ready: true, switching: false, stateText: "已连接"))
    }

    func testRootHintDetailKeepsFailuresUnderTheAndroidHint() {
        // Failures and ended access stay readable under the hint.
        for failure in ["暂时无法读取本机登录信息。", "设备数据暂时无法访问，请解锁后重试。", "当前目标已停止共享或电脑配对已解除。"] {
            XCTAssertEqual(WorkRootHint.text(hasTarget: false, ready: false, switching: false, stateText: failure), "点顶部的「选择目标」开始使用。")
            XCTAssertEqual(WorkRootHint.detail(hasTarget: false, ready: false, switching: false, stateText: failure), failure)
        }
        let waiting = "连接超时。 正在等待重连。"
        XCTAssertEqual(WorkRootHint.text(hasTarget: true, ready: false, switching: false, stateText: waiting), "目标尚未连接。")
        XCTAssertEqual(WorkRootHint.detail(hasTarget: true, ready: false, switching: false, stateText: waiting), waiting)
        // Idle and progress texts add nothing; a switch's status is already the hint itself.
        for state in ["请选择目标", "准备连接", "正在读取账号", "请登录 MyCodex 账号", "正在连接", "正在请求电脑打开目标",
                      "正在建立安全连接", "正在恢复目标状态", "已断开", "后台已断开，电脑上的任务继续执行", ""] {
            XCTAssertNil(WorkRootHint.detail(hasTarget: true, ready: false, switching: false, stateText: state), state)
            XCTAssertNil(WorkRootHint.detail(hasTarget: false, ready: false, switching: false, stateText: state), state)
        }
        XCTAssertNil(WorkRootHint.detail(hasTarget: true, ready: false, switching: true, stateText: "正在连接 合成目标…"))
        XCTAssertNil(WorkRootHint.detail(hasTarget: false, ready: false, switching: false, stateText: "已取消切换。当前尚未选择目标。"))
        XCTAssertNil(WorkRootHint.detail(hasTarget: true, ready: true, switching: false, stateText: "已连接"))
    }

    func testRootWithoutTargetShowsOnlyTheStartHintAtTheTop() async throws {
        let harness = try await EnvironmentHarness.make()
        defer { harness.cleanup() }
        let environment = harness.environment()
        await environment.start()
        await waitUntil { environment.targetsLoaded }
        let host = try WindowHost(WorkspacesViewController(environment: environment, mode: .coding))
        defer { host.close() }
        let controller = try XCTUnwrap(host.root as? WorkspacesViewController)
        XCTAssertNil(controller.contentUnavailableConfiguration, "Android shows a plain line, not a centred empty state")
        let hint = try XCTUnwrap(label("workspaces.hint", in: controller.view))
        XCTAssertEqual(hint.text, "点顶部的「选择目标」开始使用。")
        XCTAssertEqual(hint.textAlignment, .natural)
        XCTAssertEqual(label("workspaces.hintDetail", in: controller.view)?.isHidden, true, "Nothing failed, so there is no second line")
        XCTAssertLessThan(hint.convert(hint.bounds, to: controller.view).minY, controller.view.bounds.midY / 2, "The hint sits at the top")
        XCTAssertEqual(controller.tableView.numberOfSections, 0)
        XCTAssertNil(controller.navigationItem.rightBarButtonItem)
    }

    func testOfficeRootWithoutLoadedWorkspaceSaysUnavailableWithDisabledCreate() async throws {
        let harness = try await EnvironmentHarness.make(connections: [ScriptedConnection(connectError: TransportError.disconnected)])
        defer { harness.cleanup() }
        try await harness.registry.saveVerified(harness.binding(hostName: "合成办公目标"))
        // No reconnect attempt during the test.
        let environment = harness.environment(sleep: { _ in try await Task.sleep(for: .seconds(60)) })
        await environment.start()
        await waitUntil { environment.binding != nil && harness.connections.count > 0 }
        defer { environment.disconnect() }
        XCTAssertFalse(environment.isReady)
        let host = try WindowHost(WorkspacesViewController(environment: environment, mode: .office))
        defer { host.close() }
        let controller = try XCTUnwrap(host.root as? WorkspacesViewController)
        // Android's top bar always offers "新建会话"; it is disabled until the office workspace is known.
        let create = try XCTUnwrap(controller.navigationItem.rightBarButtonItem)
        XCTAssertEqual(create.title, "新建会话")
        XCTAssertFalse(create.isEnabled)
        XCTAssertEqual(label("workspaces.hint", in: controller.view)?.text, "目标尚未连接。")
        controller.tableView.layoutIfNeeded()
        let status = try XCTUnwrap(controller.tableView.visibleCells.first { $0.accessibilityIdentifier == "workspaces.status" })
        XCTAssertEqual((status.contentConfiguration as? UIListContentConfiguration)?.text, "办公会话暂不可用。")
    }

    // MARK: Delete dialog

    func testDeletionDialogMatchesAndroidAndPassesTheHistoryChoice() async throws {
        let host = try WindowHost(UIViewController())
        defer { host.close() }
        let results = Recorder<Bool>()
        func present() async throws -> DeletionConfirmationController {
            host.root.confirmRemoteDeletion(title: "删除会话", name: "合成会话") { results.values.append($0) }
            return try await host.presented(DeletionConfirmationController.self)
        }

        var dialog = try await present()
        let texts = labels(in: dialog.view).compactMap(\.text)
        XCTAssertEqual(Array(texts.prefix(3)), ["删除会话", "删除“合成会话”？", "同时删除本地历史记录"])
        XCTAssertTrue(dialog.view.accessibilityViewIsModal)
        XCTAssertEqual(dialog.historySwitch.accessibilityLabel, "同时删除本地历史记录")
        XCTAssertFalse(dialog.historySwitch.isOn, "Android starts with the history kept")
        XCTAssertEqual(dialog.cancelButton.configuration?.title, "取消")
        XCTAssertEqual(dialog.deleteButton.configuration?.title, "删除")
        XCTAssertTrue(dialog.deleteButton.isEnabled)
        dialog.cancelButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(results.values, [], "取消 deletes nothing")

        dialog = try await present()
        dialog.deleteButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(results.values, [false])

        dialog = try await present()
        XCTAssertFalse(dialog.historySwitch.isOn, "Each dialog starts unchecked")
        dialog.historySwitch.setOn(true, animated: false)
        dialog.deleteButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(results.values, [false, true])

        dialog = try await present()
        XCTAssertTrue(dialog.accessibilityPerformEscape(), "The VoiceOver escape gesture cancels")
        try await host.dismissed()
        XCTAssertEqual(results.values, [false, true])
    }

    /// 取消, the escape gesture and a tap outside the card close the dialog without deleting and
    /// tell the owner, which returns VoiceOver to the row; a tap on the card does nothing.
    func testEveryCancelPathReportsCancellationOnce() async throws {
        let host = try WindowHost(UIViewController())
        defer { host.close() }
        let results = Recorder<Bool>(), cancels = Recorder<Int>()
        func present() async throws -> DeletionConfirmationController {
            host.root.confirmRemoteDeletion(title: "删除会话", name: "合成会话", cancelled: { cancels.values.append(1) }) {
                results.values.append($0)
            }
            return try await host.presented(DeletionConfirmationController.self)
        }

        var dialog = try await present()
        dialog.cancelButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(cancels.values.count, 1)

        dialog = try await present()
        _ = dialog.accessibilityPerformEscape()
        try await host.dismissed()
        XCTAssertEqual(cancels.values.count, 2)

        dialog = try await present()
        dialog.view.layoutIfNeeded()
        dialog.handleTap(at: CGPoint(x: dialog.view.bounds.midX, y: dialog.view.bounds.midY))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(host.root.presentedViewController === dialog, "A tap on the card keeps the dialog")
        dialog.handleTap(at: CGPoint(x: 4, y: 4))
        try await host.dismissed()
        XCTAssertEqual(cancels.values.count, 3)

        dialog = try await present()
        dialog.deleteButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(cancels.values.count, 3, "删除 is not a cancellation")
        XCTAssertEqual(results.values, [false])
    }

    /// VoiceOver must not reach the page below: the presentation container is modal (only a modal
    /// view's siblings are hidden), and the dialog's title is read first.
    func testDialogIsModalForVoiceOverAndStartsAtItsTitle() async throws {
        let host = try WindowHost(UIViewController())
        defer { host.close() }
        let focus = FocusRecorder(); defer { focus.stop() }
        host.root.confirmRemoteDeletion(title: "删除工作区", name: "合成项目") { _ in }
        let dialog = try await host.presented(DeletionConfirmationController.self)
        try await waitUntilTrue { !focus.notifications.isEmpty }
        let container = try XCTUnwrap(dialog.presentationController?.containerView)
        XCTAssertTrue(container.accessibilityViewIsModal)
        XCTAssertTrue(dialog.view.accessibilityViewIsModal)
        XCTAssertTrue(dialog.view.isDescendant(of: container))
        XCTAssertFalse(host.navigation.view.isDescendant(of: container), "The page below lies outside the modal container")
        XCTAssertTrue(container.superview?.subviews.contains { host.navigation.view.isDescendant(of: $0) } == true,
                      "The page below is a sibling of the modal container, which VoiceOver then ignores")
        let first = try XCTUnwrap(focus.notifications.first)
        XCTAssertEqual(first.0, .screenChanged)
        XCTAssertEqual((first.1 as? UILabel)?.text, "删除工作区")
        dialog.cancelButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
    }

    func testDeletionDialogFollowsAvailability() async throws {
        let host = try WindowHost(UIViewController())
        defer { host.close() }
        let results = Recorder<Bool>()
        let available = Recorder<Bool>(); available.values = [false]
        host.root.confirmRemoteDeletion(title: "删除工作区", name: "合成项目", canConfirm: { available.values.last == true }) {
            results.values.append($0)
        }
        let dialog = try await host.presented(DeletionConfirmationController.self)
        XCTAssertEqual(labels(in: dialog.view).first?.text, "删除工作区")
        XCTAssertFalse(dialog.deleteButton.isEnabled)
        XCTAssertFalse(dialog.historySwitch.isEnabled)
        dialog.deleteButton.sendActions(for: .primaryActionTriggered)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertTrue(host.root.presentedViewController === dialog, "An unavailable 删除 keeps the dialog open")
        XCTAssertEqual(results.values, [])
        available.values.append(true)
        dialog.availabilityChanged()
        XCTAssertTrue(dialog.deleteButton.isEnabled)
        dialog.deleteButton.sendActions(for: .primaryActionTriggered)
        try await host.dismissed()
        XCTAssertEqual(results.values, [false])
    }

    // MARK: Rename prompt

    func testRenamePromptDisablesConfirmForABlankTitle() async throws {
        let host = try WindowHost(UIViewController())
        defer { host.close() }
        let submitted = Recorder<String>()
        host.root.askText(title: "编辑标题", initial: "  ", fieldLabel: "标题", confirmTitle: "确定") { submitted.values.append($0) }
        var alert = try await host.presented(UIAlertController.self)
        var confirm = try XCTUnwrap(alert.actions.first { $0.title == "确定" })
        XCTAssertFalse(confirm.isEnabled, "Android disables 确定 for a blank title")
        let field = try XCTUnwrap(alert.textFields?.first)
        field.text = "新标题"; field.sendActions(for: .editingChanged)
        XCTAssertTrue(confirm.isEnabled)
        field.text = " \n "; field.sendActions(for: .editingChanged)
        XCTAssertFalse(confirm.isEnabled)
        alert.dismiss(animated: false)
        try await host.dismissed()

        host.root.askText(title: "编辑标题", initial: "标题", fieldLabel: "标题", confirmTitle: "确定", canConfirm: { false }) { submitted.values.append($0) }
        alert = try await host.presented(UIAlertController.self)
        confirm = try XCTUnwrap(alert.actions.first { $0.title == "确定" })
        XCTAssertFalse(confirm.isEnabled, "Unavailable writes keep 确定 disabled")
        alert.dismiss(animated: false)
        try await host.dismissed()
        XCTAssertEqual(submitted.values, [])
    }

    // MARK: Helpers

    private func waitUntilTrue(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true", file: file, line: line)
        throw TransportError.timeout
    }

    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    private func labels(in view: UIView) -> [UILabel] { descendants(view).compactMap { $0 as? UILabel } }
    private func label(_ identifier: String, in view: UIView) -> UILabel? {
        labels(in: view).first { $0.accessibilityIdentifier == identifier }
    }
}

@MainActor
private final class Recorder<Value> {
    var values: [Value] = []
}

/// A view controller in a navigation controller in its own key window.
@MainActor
private final class WindowHost {
    let root: UIViewController
    let navigation: UINavigationController
    private let window: UIWindow
    private let previousWindow: UIWindow?

    init(_ root: UIViewController) throws {
        self.root = root
        navigation = UINavigationController(rootViewController: root)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        previousWindow = scene.windows.first { $0.isKeyWindow }
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        window.rootViewController = navigation; window.makeKeyAndVisible()
        navigation.view.frame = window.bounds; navigation.view.layoutIfNeeded(); root.loadViewIfNeeded()
        root.view.layoutIfNeeded()
    }

    func presented<T: UIViewController>(_ type: T.Type, file: StaticString = #filePath, line: UInt = #line) async throws -> T {
        for _ in 0..<1_000 {
            if let shown = root.presentedViewController as? T, shown.isViewLoaded, root.transitionCoordinator == nil { return shown }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("\(T.self) was not presented", file: file, line: line)
        throw TransportError.timeout
    }

    func dismissed(file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<1_000 {
            if root.presentedViewController == nil { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The dialog stayed presented", file: file, line: line)
        throw TransportError.timeout
    }

    func close() {
        root.presentedViewController?.dismiss(animated: false)
        window.isHidden = true; window.rootViewController = nil
        previousWindow?.makeKeyAndVisible()
    }
}
