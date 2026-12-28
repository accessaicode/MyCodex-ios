import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class NavigationRestorationTests: XCTestCase {
    func testCanceledNamePromptRestoresProtectedTitleOnReopening() async throws {
        let files = TitleWriteGateFiles()
        let fixture = try await makeFixture(draftFiles: files)
        defer { files.resume() }
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        let key = DraftKey.title(bindingID: fixture.binding.id, mode: "coding", workspaceId: "project-a")
        sessions.askSavedTitle("新建会话", key: key, drafts: fixture.environment.drafts) { _ in XCTFail("Cancel must not create") }
        try await eventually { sessions.presentedViewController is UIAlertController }
        let alert = try XCTUnwrap(sessions.presentedViewController as? UIAlertController)
        let field = try XCTUnwrap(alert.textFields?.first)
        files.holdNextWrite()
        field.text = "较早名称"; field.sendActions(for: .editingChanged)
        try await eventually { files.waiting }
        field.text = "仍在编辑的会话名称"; field.sendActions(for: .editingChanged)
        alert.dismiss(animated: false)
        try await eventually { sessions.presentedViewController == nil }
        sessions.askSavedTitle("新建会话", key: key, drafts: fixture.environment.drafts) { _ in XCTFail("Reopening must not create") }
        files.resume()
        try await eventually { sessions.presentedViewController is UIAlertController }
        XCTAssertEqual((sessions.presentedViewController as? UIAlertController)?.textFields?.first?.text, "仍在编辑的会话名称")
        sessions.presentedViewController?.dismiss(animated: false)
    }
    func testLateCreationCannotReplaceANewerWorkspaceNavigation() async throws {
        let fixture = try await makeFixture(workspaces: ["project-a", "project-b"])
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        let oldSessions = try XCTUnwrap(fixture.navigation.viewControllers.compactMap { $0 as? SessionsViewController }.first)
        fixture.navigation.popToRootViewController(animated: false)
        let source = try XCTUnwrap(fixture.controller.tableView.dataSource as? UITableViewDiffableDataSource<Int, String>)
        fixture.controller.tableView(fixture.controller.tableView, didSelectRowAt: try XCTUnwrap(source.indexPath(for: "project-b")))
        try await eventually { (fixture.navigation.topViewController as? SessionsViewController)?.workspace.id == "project-b" }
        let newerTop = fixture.navigation.topViewController
        oldSessions.openConversation?(try Conversation(.object(["id": .string("late-created"), "workspaceId": .string("project-a")])))
        XCTAssertTrue(fixture.navigation.topViewController === newerTop)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == "project-b" }
    }
    func testWorkspaceReloadReconfiguresExistingVisibleIdentity() async throws {
        let fixture = try await makeFixture(workspaces: ["project-b"])
        defer { fixture.close() }
        try await eventually {
            fixture.controller.tableView.layoutIfNeeded()
            return fixture.controller.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) != nil
        }
        await fixture.gateway.setNameSuffix("已更新")
        fixture.controller.refreshControl?.sendActions(for: .valueChanged)
        try await eventually {
            fixture.controller.tableView.layoutIfNeeded()
            return (fixture.controller.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?.contentConfiguration as? UIListContentConfiguration)?.text == "主机项目 project-b已更新"
        }
    }

    func testSessionReloadReconfiguresRenamedVisibleIdentity() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        try await eventually {
            sessions.tableView.layoutIfNeeded()
            return (sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?.contentConfiguration as? UIListContentConfiguration)?.text == "主机当前会话名称"
        }
        await fixture.gateway.setNameSuffix("已更新")
        sessions.refreshControl?.sendActions(for: .valueChanged)
        try await eventually {
            sessions.tableView.layoutIfNeeded()
            return (sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?.contentConfiguration as? UIListContentConfiguration)?.text == "主机当前会话名称已更新"
        }
    }
    func testFreshUIKitAssemblyRestoresOnlyHostVerifiedWorkspaceAndSession() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await eventually { fixture.navigation.topViewController is ConversationViewController }
        let chat = try XCTUnwrap(fixture.navigation.topViewController as? ConversationViewController)
        XCTAssertEqual(fixture.navigation.viewControllers.count, 3)
        XCTAssertEqual(chat.state.conversation.id, "chat-a")
        XCTAssertEqual(chat.state.conversation.title, "主机当前会话名称")
        XCTAssertEqual(chat.state.key.bindingID, fixture.binding.id)
        let calls = await fixture.gateway.calls
        XCTAssertTrue(calls.contains("coding.workspaces.list"))
        XCTAssertTrue(calls.contains("coding.sessions.list"))
    }

    func testMissingWorkspaceClearsRecordAndStaysAtWorkspaceList() async throws {
        let fixture = try await makeFixture(workspaces: ["project-b"])
        defer { fixture.close() }
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == nil }
        XCTAssertTrue(fixture.navigation.topViewController === fixture.controller)
        let calls = await fixture.gateway.calls
        XCTAssertFalse(calls.contains("coding.sessions.list"), "A missing workspace must never be opened or queried for sessions")
    }

    func testMissingSessionKeepsVerifiedWorkspaceWithoutRevivingSession() async throws {
        let fixture = try await makeFixture(sessions: [])
        defer { fixture.close() }
        try await eventually { fixture.navigation.topViewController is SessionsViewController }
        XCTAssertEqual(fixture.navigation.viewControllers.count, 2)
        let saved = try await fixture.selection.load(binding: fixture.binding.id, mode: .coding)
        XCTAssertEqual(saved.workspaceID, "project-a"); XCTAssertNil(saved.sessionID)
    }

    func testNewWorkspaceChoiceWhileOldLookupWaitsCannotBeReplacedByRestore() async throws {
        let fixture = try await makeFixture(workspaces: ["project-a", "project-b"], holdSessions: true)
        defer { fixture.close() }
        try await eventually { await fixture.gateway.waitingForSessions }
        let source = try XCTUnwrap(fixture.controller.tableView.dataSource as? UITableViewDiffableDataSource<Int, String>)
        let selected = try XCTUnwrap(source.indexPath(for: "project-b"))
        fixture.controller.tableView(fixture.controller.tableView, didSelectRowAt: selected)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == "project-b" }
        await fixture.gateway.releaseSessions()
        try await eventually { fixture.navigation.topViewController is SessionsViewController }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual((fixture.navigation.topViewController as? SessionsViewController)?.workspace.id, "project-b")
        XCTAssertFalse(fixture.navigation.viewControllers.contains { $0 is ConversationViewController })
        let saved = try await fixture.selection.load(binding: fixture.binding.id, mode: .coding)
        XCTAssertEqual(saved.workspaceID, "project-b"); XCTAssertNil(saved.sessionID)
    }

    func testRemovedTargetCannotReopenFromLateHostSnapshot() async throws {
        let fixture = try await makeFixture(holdSessions: true)
        defer { fixture.close() }
        try await eventually { await fixture.gateway.waitingForSessions }
        // The same durable fence is used before the visible archive/delete operation.
        try await fixture.selection.forgetWorkspace("project-a", binding: fixture.binding.id, mode: .coding)
        await fixture.gateway.releaseSessions()
        try await eventually { await fixture.gateway.sessionReplies > 0 }
        for _ in 0..<30 { await Task.yield() }
        XCTAssertTrue(fixture.navigation.topViewController === fixture.controller)
        let saved = try await fixture.selection.load(binding: fixture.binding.id, mode: .coding)
        XCTAssertNil(saved.workspaceID); XCTAssertNil(saved.sessionID)
    }

    func testReturningFromNestedConversationPersistsTheVisibleSourceConversation() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        let original = try XCTUnwrap(fixture.navigation.topViewController as? ConversationViewController)
        let fork = try Conversation(.object(["id": .string("fork"), "workspaceId": .string("project-a"), "title": .string("合成分叉")]))
        // Form the nested stack used by a from-turn fork; the navigation delegate must persist it.
        let context = try fixture.environment.makeContext()
        let forkState = ConversationState(repository: ConversationRepository(gateway: context.gateway, mode: .coding), conversation: fork, mode: .coding,
            binding: fixture.binding.id, drafts: fixture.environment.drafts, preferences: fixture.environment.preferences,
            isCurrent: { fixture.environment.isCurrent(context) })
        fixture.navigation.pushViewController(ConversationViewController(state: forkState), animated: false)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).sessionID == "fork" }
        XCTAssertEqual(fixture.navigation.viewControllers.count, 4)
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).sessionID == "chat-a" }
        XCTAssertTrue(fixture.navigation.topViewController === original)
    }

    func testReturningToSessionsThenRootClearsOnlyTheCorrespondingSelection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        try await eventually {
            let saved = try await fixture.selection.load(binding: fixture.binding.id, mode: .coding)
            return saved.workspaceID == "project-a" && saved.sessionID == nil
        }
        XCTAssertTrue(fixture.navigation.topViewController is SessionsViewController)
        try await eventually {
            fixture.navigation.visibleViewController is SessionsViewController && fixture.navigation.transitionCoordinator == nil
        }
        fixture.navigation.popViewController(animated: false)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == nil }
        XCTAssertTrue(fixture.navigation.topViewController === fixture.controller)
    }

    // MARK: Android list parity

    /// Android `CodingWorkspaceRow`: name and path only; "工作区操作" through a long press and the
    /// same TalkBack actions, and "删除" asks with Android's dialog.
    func testWorkspaceRowsHaveNoIconOrButtonAndOfferActionsThroughMenuAndVoiceOver() async throws {
        let fixture = try await makeFixture(workspaces: ["project-b"])
        defer { fixture.close() }
        let source = try XCTUnwrap(fixture.controller.tableView.dataSource as? UITableViewDiffableDataSource<Int, String>)
        var cell: UITableViewCell?
        try await eventually {
            fixture.controller.tableView.layoutIfNeeded()
            cell = source.indexPath(for: "project-b").flatMap { fixture.controller.tableView.cellForRow(at: $0) }
            return cell?.accessibilityCustomActions?.isEmpty == false
        }
        let row = try XCTUnwrap(cell)
        let content = try XCTUnwrap(row.contentConfiguration as? UIListContentConfiguration)
        XCTAssertNil(content.image, "Android rows have no icon")
        XCTAssertNil(row.accessoryView, "Android rows have no trailing menu button")
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["归档", "删除"])
        let index = try XCTUnwrap(source.indexPath(for: "project-b"))
        XCTAssertNotNil(fixture.controller.tableView(fixture.controller.tableView, contextMenuConfigurationForRowAt: index, point: .zero),
                        "A long press opens 工作区操作")

        let delete = try XCTUnwrap(row.accessibilityCustomActions?.last)
        XCTAssertEqual(delete.actionHandler?(delete), true)
        try await eventually { (fixture.navigation.presentedViewController as? DeletionConfirmationController)?.isViewLoaded == true }
        let dialog = try XCTUnwrap(fixture.navigation.presentedViewController as? DeletionConfirmationController)
        let texts = descendants(dialog.view).compactMap { ($0 as? UILabel)?.text }
        XCTAssertEqual(Array(texts.prefix(2)), ["删除工作区", "删除“主机项目 project-b”？"])
        XCTAssertFalse(dialog.historySwitch.isOn)
        // The dialog stays while the target disconnects, with 删除 unavailable.
        fixture.environment.disconnect()
        XCTAssertFalse(dialog.deleteButton.isEnabled)
        let focus = FocusRecorder(); defer { focus.stop() }
        dialog.cancelButton.sendActions(for: .primaryActionTriggered)
        try await eventually { fixture.navigation.presentedViewController == nil }
        // 取消 returns VoiceOver to the row the dialog was opened from.
        try await eventually {
            fixture.controller.tableView.layoutIfNeeded()
            let current = source.indexPath(for: "project-b").flatMap { fixture.controller.tableView.cellForRow(at: $0) }
            return current != nil && focus.layoutTargets.last === current
        }
        let calls = await fixture.gateway.calls
        XCTAssertFalse(calls.contains { $0.contains("workspace.delete") })
    }

    /// Android `CodingSessionRow`: title and metadata only; "会话操作" through a long press and the
    /// same TalkBack actions. The delete dialog follows the list's connection while it is open.
    func testSessionRowsHaveNoButtonAndTheDeleteDialogFollowsTheConnection() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        var cell: UITableViewCell?
        try await eventually {
            sessions.tableView.layoutIfNeeded()
            cell = sessions.tableView.numberOfSections > 0 ? sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) : nil
            return cell?.accessibilityCustomActions?.isEmpty == false
        }
        let row = try XCTUnwrap(cell)
        XCTAssertNil(row.accessoryView)
        // Android adds 统计 and 目标 first; without a shell the host's capabilities are unknown, so they stay.
        XCTAssertEqual(row.accessibilityCustomActions?.map(\.name), ["统计", "目标", "重命名", "归档", "删除"])
        XCTAssertNotNil(sessions.tableView(sessions.tableView, contextMenuConfigurationForRowAt: IndexPath(row: 0, section: 0), point: .zero))

        let delete = try XCTUnwrap(row.accessibilityCustomActions?.last)
        XCTAssertEqual(delete.actionHandler?(delete), true)
        try await eventually { (fixture.navigation.presentedViewController as? DeletionConfirmationController)?.isViewLoaded == true }
        let dialog = try XCTUnwrap(fixture.navigation.presentedViewController as? DeletionConfirmationController)
        XCTAssertEqual(descendants(dialog.view).compactMap { ($0 as? UILabel)?.text }.prefix(2), ["删除会话", "删除“主机当前会话名称”？"])
        XCTAssertTrue(dialog.deleteButton.isEnabled)
        fixture.environment.disconnect()
        try await eventually { !dialog.deleteButton.isEnabled }
        XCTAssertFalse(dialog.historySwitch.isEnabled)
        XCTAssertTrue(fixture.navigation.presentedViewController === dialog, "A disconnect keeps the dialog open")
        let focus = FocusRecorder(); defer { focus.stop() }
        dialog.cancelButton.sendActions(for: .primaryActionTriggered)
        try await eventually { fixture.navigation.presentedViewController == nil }
        try await eventually {
            sessions.tableView.layoutIfNeeded()
            let current = sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0))
            return current != nil && focus.layoutTargets.last === current
        }
        // Offline rows keep no actions (Android `actionsEnabled = canOperate`).
        try await eventually {
            sessions.tableView.layoutIfNeeded()
            return sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0))?.accessibilityCustomActions == nil
        }
    }

    /// Android `openCreatedCodingSession` replaces the chat with the fork, so Back returns to the
    /// session list instead of the source chat.
    func testForkReplacesTheSourceChat() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        let original = try XCTUnwrap(fixture.navigation.topViewController as? ConversationViewController)
        let open = try XCTUnwrap(original.openCreatedSession)
        open(try Conversation(.object(["id": .string("fork"), "workspaceId": .string("project-a"), "title": .string("合成分叉")])))
        try await eventually {
            (fixture.navigation.topViewController as? ConversationViewController)?.state.conversation.id == "fork"
                && fixture.navigation.transitionCoordinator == nil
        }
        XCTAssertEqual(fixture.navigation.viewControllers.count, 3)
        XCTAssertTrue(fixture.navigation.viewControllers[1] is SessionsViewController)
        XCTAssertFalse(fixture.navigation.viewControllers.contains { $0 === original })
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).sessionID == "fork" }
        fixture.navigation.popViewController(animated: false)
        XCTAssertTrue(fixture.navigation.topViewController is SessionsViewController)
    }

    /// Android keeps session rows enabled offline: the chat opens with its draft and the offline
    /// notice, and adopts the target's connection once it is back without rebuilding the pages.
    func testOfflineSessionRowOpensTheChatWhichFollowsTheReconnect() async throws {
        let fixture = try await makeFixture(reconnects: 1)
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        try await eventually {
            sessions.tableView.numberOfSections > 0 && sessions.tableView.numberOfRows(inSection: 0) == 1
                && fixture.navigation.transitionCoordinator == nil
        }
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).sessionID == nil }
        fixture.environment.disconnect()
        sessions.tableView(sessions.tableView, didSelectRowAt: IndexPath(row: 0, section: 0))
        try await eventually { fixture.navigation.topViewController is ConversationViewController && fixture.navigation.transitionCoordinator == nil }
        let chat = try XCTUnwrap(fixture.navigation.topViewController as? ConversationViewController)
        XCTAssertEqual(chat.state.conversation.id, "chat-a")
        XCTAssertFalse(chat.state.isCurrent(), "The chat opens offline")
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).sessionID == "chat-a" }

        fixture.environment.retry()
        try await eventually { fixture.environment.isReady && chat.state.isCurrent() }
        for _ in 0..<30 { await Task.yield() }
        XCTAssertTrue(fixture.navigation.topViewController === chat, "The reconnect keeps the page the user opened")
        XCTAssertEqual(fixture.navigation.viewControllers.count, 3)
    }

    /// Android opens a project's session list offline; it loads once the target is connected.
    func testOfflineProjectRowOpensItsSessionsWhichLoadAfterTheReconnect() async throws {
        let fixture = try await makeFixture(reconnects: 1)
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popToRootViewController(animated: false)
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == nil }
        fixture.environment.disconnect()
        let source = try XCTUnwrap(fixture.controller.tableView.dataSource as? UITableViewDiffableDataSource<Int, String>)
        fixture.controller.tableView(fixture.controller.tableView, didSelectRowAt: try XCTUnwrap(source.indexPath(for: "project-a")))
        try await eventually { fixture.navigation.topViewController is SessionsViewController && fixture.navigation.transitionCoordinator == nil }
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        XCTAssertEqual(sessions.title, "会话")
        XCTAssertEqual(sessions.workspace.id, "project-a")
        XCTAssertEqual(sessions.navigationItem.rightBarButtonItem?.isEnabled, false, "新建会话 waits for the connection")
        XCTAssertTrue(sessions.tableView.numberOfSections == 0 || sessions.tableView.numberOfRows(inSection: 0) == 0)
        XCTAssertEqual(visibleHeaderTexts(sessions), ["主机项目 project-a", "项目中的会话", "目标尚未连接。"],
                       "The empty page explains that the target is not connected")
        XCTAssertEqual(searchField(sessions)?.isHidden, true, "There is nothing to search yet")
        try await eventually { try await fixture.selection.load(binding: fixture.binding.id, mode: .coding).workspaceID == "project-a" }

        fixture.environment.retry()
        try await eventually {
            fixture.environment.isReady && sessions.tableView.numberOfSections > 0 && sessions.tableView.numberOfRows(inSection: 0) == 1
        }
        for _ in 0..<30 { await Task.yield() }
        XCTAssertTrue(fixture.navigation.topViewController === sessions, "The reconnect keeps the page the user opened")
        XCTAssertEqual(fixture.navigation.viewControllers.count, 2)
        XCTAssertEqual(visibleHeaderTexts(sessions), ["主机项目 project-a", "项目中的会话"])
        XCTAssertEqual(searchField(sessions)?.isHidden, false)
    }

    /// Android `adjacentItemId`: after a deletion VoiceOver moves to the next session, and to the
    /// empty-list message once no session is left.
    func testDeletingSessionsMovesFocusToTheNeighbourThenTheEmptyMessage() async throws {
        let fixture = try await makeFixture(sessions: ["chat-a", "chat-b"])
        defer { fixture.close() }
        try await waitForVisibleConversation(fixture)
        fixture.navigation.popViewController(animated: false)
        let sessions = try XCTUnwrap(fixture.navigation.topViewController as? SessionsViewController)
        let focus = FocusRecorder(); defer { focus.stop() }
        for remaining in [1, 0] {
            var cell: UITableViewCell?
            try await eventually {
                sessions.tableView.layoutIfNeeded()
                cell = sessions.tableView.numberOfSections > 0 && sessions.tableView.numberOfRows(inSection: 0) == remaining + 1
                    ? sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) : nil
                return cell?.accessibilityCustomActions?.isEmpty == false && fixture.navigation.transitionCoordinator == nil
            }
            let delete = try XCTUnwrap(cell?.accessibilityCustomActions?.last)
            XCTAssertEqual(delete.name, "删除")
            _ = delete.actionHandler?(delete)
            try await eventually { (fixture.navigation.presentedViewController as? DeletionConfirmationController)?.isViewLoaded == true }
            let dialog = try XCTUnwrap(fixture.navigation.presentedViewController as? DeletionConfirmationController)
            try await eventually { fixture.navigation.transitionCoordinator == nil }
            dialog.deleteButton.sendActions(for: .primaryActionTriggered)
            try await eventually {
                sessions.tableView.layoutIfNeeded()
                let table: UITableView = sessions.tableView
                guard (0..<table.numberOfSections).reduce(0, { $0 + table.numberOfRows(inSection: $1) }) == remaining else { return false }
                if remaining > 0 { return focus.layoutTargets.last === sessions.tableView.cellForRow(at: IndexPath(row: 0, section: 0)) }
                return (focus.layoutTargets.last as? UILabel)?.text == "还没有会话。可从右上角新建会话。"
            }
        }
        let calls = await fixture.gateway.calls
        XCTAssertEqual(calls.filter { $0 == "coding.session.delete" }.count, 2)
    }

    private func visibleHeaderTexts(_ sessions: SessionsViewController) -> [String] {
        guard let header = sessions.tableView.tableHeaderView else { return [] }
        return descendants(header).compactMap { $0 as? UILabel }.filter { label in
            !label.isHidden && !(searchField(sessions).map(label.isDescendant(of:)) ?? false)
        }.compactMap(\.text)
    }
    private func searchField(_ sessions: SessionsViewController) -> UITextField? {
        sessions.tableView.tableHeaderView.flatMap { descendants($0).lazy.compactMap { $0 as? UITextField }.first }
    }

    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }

    private func makeFixture(workspaces: [String] = ["project-a"], sessions: [String] = ["chat-a"],
                             holdSessions: Bool = false, draftFiles: any DraftFileStore = MemoryDraftFiles(),
                             reconnects: Int = 0) async throws -> NavigationUIFixture {
        let files = MemoryDraftFiles()
        let gateway = NavigationGateway(workspaces: workspaces, sessions: sessions, holdSessions: holdSessions)
        let harness = try await EnvironmentHarness.make(connections: Array(repeating: gateway, count: 1 + reconnects))
        let binding = harness.binding(hostName: "合成恢复主机")
        try await harness.registry.saveVerified(binding)
        let previousSelection = NavigationSelectionStore(files: files)
        try await previousSelection.select(binding: binding.id, mode: .coding, workspaceID: "project-a", sessionID: "chat-a")
        // New actor, registry and environment model a fresh process composition over the same storage.
        let selection = NavigationSelectionStore(files: files)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Navigation-Diagnostics-" + UUID().uuidString)
        let environment = harness.environment(drafts: DraftStore(files: draftFiles), navigation: selection,
                                              preferences: LocalPreferences(defaults: harness.defaults), diagnostics: Diagnostics(directory: directory))
        await environment.start()
        try await eventually { environment.isReady }
        let controller = WorkspacesViewController(environment: environment, mode: .coding)
        let navigation = UINavigationController(rootViewController: controller)
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previousWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        window.rootViewController = navigation; window.makeKeyAndVisible()
        navigation.view.frame = window.bounds; navigation.view.layoutIfNeeded(); controller.loadViewIfNeeded()
        return NavigationUIFixture(environment: environment, controller: controller, navigation: navigation, window: window,
                                   previousWindow: previousWindow, selection: selection, binding: binding, gateway: gateway,
                                   harness: harness, directory: directory)
    }

    private func waitForVisibleConversation(_ fixture: NavigationUIFixture) async throws {
        try await eventually {
            guard let chat = fixture.navigation.topViewController as? ConversationViewController else { return false }
            return fixture.navigation.visibleViewController === chat && chat.viewIfLoaded?.window === fixture.window
                && fixture.controller.navigationController === fixture.navigation && fixture.navigation.transitionCoordinator == nil
        }
    }

    private func eventually(_ predicate: () async throws -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        // Up to 5 s: late in the full suite the main thread is busier; the conditions are unchanged.
        for _ in 0..<1_000 {
            if try await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Navigation did not reach the expected state", file: file, line: line)
        throw TransportError.timeout
    }
}

private final class TitleWriteGateFiles: DraftFileStore, @unchecked Sendable {
    private let files = MemoryDraftFiles()
    private let lock = NSLock()
    private let gate = DispatchSemaphore(value: 0)
    private var held = false
    private var entered = false
    var waiting: Bool { lock.withLock { entered } }
    func holdNextWrite() { lock.withLock { held = true; entered = false } }
    func resume() { gate.signal() }
    func read(_ key: DraftKey) throws -> Data? { try files.read(key) }
    func write(_ data: Data, for key: DraftKey) throws {
        let pause = lock.withLock { let value = held; held = false; if value { entered = true }; return value }
        if pause { gate.wait() }
        try files.write(data, for: key)
    }
    func removeAll(bindingID: BindingID) throws { try files.removeAll(bindingID: bindingID) }
}

@MainActor
private struct NavigationUIFixture {
    let environment: AppEnvironment
    let controller: WorkspacesViewController
    let navigation: UINavigationController
    let window: UIWindow
    let previousWindow: UIWindow?
    let selection: NavigationSelectionStore
    let binding: TrustedBinding
    let gateway: NavigationGateway
    let harness: EnvironmentHarness
    let directory: URL
    func close() {
        environment.disconnect(); window.isHidden = true; window.rootViewController = nil
        previousWindow?.makeKeyAndVisible()
        harness.cleanup()
        if FileManager.default.fileExists(atPath: directory.path) { try? FileManager.default.removeItem(at: directory) }
        Task { await gateway.releaseSessions() }
    }
}

private actor NavigationGateway: ClientConnection {
    private var nameSuffix = ""
    func setNameSuffix(_ value: String) { nameSuffix = value }
    private let workspaceIDs: [String]
    private var sessionIDs: [String]
    private var holdSessions: Bool
    private var sessionWait: CheckedContinuation<Void, Never>?
    private var statesContinuation: AsyncStream<ConnectionState>.Continuation?
    private var eventsContinuations: [AsyncStream<RemoteEvent>.Continuation] = []
    private(set) var calls: [String] = []
    private(set) var sessionReplies = 0
    var waitingForSessions: Bool { sessionWait != nil }
    init(workspaces: [String], sessions: [String], holdSessions: Bool) {
        workspaceIDs = workspaces; sessionIDs = sessions; self.holdSessions = holdSessions
    }
    func connect(binding: TrustedBinding, identity: DeviceIdentity) { statesContinuation?.yield(.ready) }
    func disconnect() {
        statesContinuation?.finish(); eventsContinuations.forEach { $0.finish() }; eventsContinuations.removeAll()
        releaseSessions()
    }
    func states() -> AsyncStream<ConnectionState> { AsyncStream { statesContinuation = $0 } }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { eventsContinuations.append($0) } }
    func releaseSessions() { holdSessions = false; sessionWait?.resume(); sessionWait = nil }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        calls.append(command.type)
        switch command.type {
        case "host.capabilities.get":
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([])]))
        case "interaction.pending.list":
            return RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array([])]))
        case "coding.workspaces.list":
            return RemoteEvent(eventType: command.type + ".result", payload: .object(["workspaces": .array(workspaceIDs.map {
                .object(["id": .string($0), "name": .string("主机项目 " + $0 + nameSuffix)])
            })]))
        case "coding.sessions.list":
            if holdSessions, command.payload["workspaceId"].stringValue == "project-a" {
                await withCheckedContinuation { sessionWait = $0 }
            }
            sessionReplies += 1
            return RemoteEvent(eventType: command.type + ".result", payload: .object(["sessions": .array(sessionIDs.map {
                .object(["id": .string($0), "workspaceId": command.payload["workspaceId"], "title": .string("主机当前会话名称" + nameSuffix)])
            })]))
        case "coding.messages.list":
            return RemoteEvent(eventType: command.type + ".result", payload: .object(["messages": .array([]), "generating": .bool(false)]))
        case "coding.session.delete", "coding.session.archive":
            let id = command.payload["sessionId"]
            sessionIDs.removeAll { .string($0) == id }
            return RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: "coding.session.operation.result",
                               payload: .object(["sessionId": id, "removed": .bool(true)]))
        default: throw TransportError.remote("unsupported_command")
        }
    }
}

/// Records the VoiceOver focus moves pages request, instead of posting them.
@MainActor
final class FocusRecorder {
    private(set) var notifications: [(UIAccessibility.Notification, Any?)] = []
    private let original = VoiceOverFocus.post
    init() {
        VoiceOverFocus.post = { [weak self] notification, argument in self?.notifications.append((notification, argument)) }
    }
    /// The elements focused after layout changes, in order.
    var layoutTargets: [AnyObject] { notifications.filter { $0.0 == .layoutChanged }.compactMap { $0.1.map { $0 as AnyObject } } }
    func stop() { VoiceOverFocus.post = original }
}
