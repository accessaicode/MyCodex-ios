import UIKit
import XCTest
@testable import MyCodex

/// Drives the production UITextView, button action and advertised UIKeyCommand.
/// Public UITextInput composition APIs exercise marked ranges; this is not an IME UI test.
@MainActor
final class ComposerTests: XCTestCase {
    func testMarkedChineseCompositionBlocksButtonAndCommandReturnUntilCommitted() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        fixture.input.insertText("开始")
        fixture.input.setMarkedText("中文", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertNotNil(fixture.input.markedTextRange)
        let composed = fixture.input.text

        await fixture.state.refresh()
        XCTAssertEqual(fixture.input.text, composed)
        XCTAssertNotNil(fixture.input.markedTextRange, "A host refresh must not commit or replace composition")
        fixture.send.sendActions(for: .primaryActionTriggered)
        try dispatchCommandReturn(fixture.controller)
        await settle()
        let blockedCount = await fixture.gateway.sentTexts.count
        XCTAssertEqual(blockedCount, 0)
        XCTAssertFalse(fixture.state.sending)
        XCTAssertNil(fixture.state.submission)

        fixture.input.unmarkText()
        XCTAssertNil(fixture.input.markedTextRange)
        try dispatchCommandReturn(fixture.controller)
        try await eventually { await fixture.gateway.sentTexts.count == 1 }
        let sent = await fixture.gateway.sentTexts
        XCTAssertEqual(sent, ["开始中文"])
        await fixture.gateway.accept()
        try await eventually { fixture.state.submission?.status == .accepted && !fixture.state.sending }
    }

    func testPlainReturnInsertsNewlineWithoutSending() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        fixture.input.insertText("第一行")
        fixture.input.insertText("\n")
        fixture.input.insertText("第二行")
        XCTAssertEqual(fixture.input.text, "第一行\n第二行")
        XCTAssertEqual(fixture.state.text, "第一行\n第二行", "Production delegate must observe text input")
        await settle()
        let sentCount = await fixture.gateway.sentTexts.count
        XCTAssertEqual(sentCount, 0)
        XCTAssertNil(fixture.state.submission)
        XCTAssertFalse(fixture.controller.keyCommands?.contains(where: {
            $0.input == "\r" && $0.modifierFlags.isEmpty
        }) ?? false, "Plain Return must remain a text editing command")
    }

    func testRapidCommandReturnAndButtonDoNotDuplicateSubmission() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        fixture.input.insertText("只发送一次")
        try dispatchCommandReturn(fixture.controller)
        try dispatchCommandReturn(fixture.controller)
        fixture.send.sendActions(for: .primaryActionTriggered)
        try await eventually { await fixture.gateway.sentTexts.count == 1 }
        XCTAssertTrue(fixture.state.sending)
        XCTAssertFalse(fixture.send.isEnabled)
        await settle()
        let sent = await fixture.gateway.sentTexts
        XCTAssertEqual(sent, ["只发送一次"])
        await fixture.gateway.accept()
        try await eventually { fixture.state.submission?.status == .accepted && !fixture.state.sending }
    }

    func testNewerTextAndSelectionSurviveAcceptedSendAndRefresh() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        fixture.input.insertText("原提交内容")
        fixture.send.sendActions(for: .primaryActionTriggered)
        try await eventually { await fixture.gateway.sentTexts.count == 1 }

        fixture.input.selectedRange = NSRange(location: 0, length: fixture.input.text.utf16.count)
        let newer = "新草稿 👩🏽‍💻\n第二行"
        fixture.input.insertText(newer)
        let selection = NSRange(location: 0, length: 3)
        fixture.input.selectedRange = selection
        XCTAssertEqual(fixture.state.text, newer)
        await fixture.state.refresh()
        XCTAssertEqual(fixture.input.selectedRange, selection)

        await fixture.gateway.accept()
        try await eventually { fixture.state.submission?.status == .accepted && !fixture.state.sending }
        XCTAssertEqual(fixture.input.text, newer)
        XCTAssertEqual(fixture.state.text, newer)
        XCTAssertEqual(fixture.input.selectedRange, selection, "Acknowledgement must not replace unchanged editor text")
        let saved = try await fixture.drafts.load(fixture.state.key)
        XCTAssertEqual(saved.text, newer)
        XCTAssertEqual(saved.submission?.status, .accepted)
        let sent = await fixture.gateway.sentTexts
        XCTAssertEqual(sent, ["原提交内容"])
    }

    func testAcceptedSendShowsAndroidStopControlAboveInput() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let stop = try XCTUnwrap(find(fixture.controller.view, id: "conversation.stop") as? UIButton)
        let insert = try XCTUnwrap(find(fixture.controller.view, id: "conversation.insert") as? UIButton)
        XCTAssertTrue(stop.isHidden, "The stop control appears only while a task runs")
        XCTAssertEqual(insert.accessibilityLabel, "插入插件或技能")
        XCTAssertTrue(insert.isEnabled)
        fixture.input.insertText("开始运行")
        fixture.send.sendActions(for: .primaryActionTriggered)
        try await eventually { await fixture.gateway.sentTexts.count == 1 }
        XCTAssertEqual(fixture.send.accessibilityLabel, "发送中")
        XCTAssertEqual(fixture.send.configuration?.showsActivityIndicator, true)
        await fixture.gateway.accept()
        try await eventually { fixture.state.submission?.status == .accepted && !fixture.state.sending }
        XCTAssertFalse(stop.isHidden)
        XCTAssertEqual(stop.configuration?.title, "正在运行 · 停止")
        XCTAssertTrue(stop.isEnabled)
        XCTAssertEqual(fixture.send.accessibilityLabel, "发送")
        XCTAssertEqual(fixture.send.configuration?.showsActivityIndicator, false)
    }

    func testDisconnectedChatKeepsDraftAndDisablesRemoteActions() async throws {
        let gateway = ComposerGateway()
        let drafts = DraftStore(files: MemoryDraftFiles())
        let conversation = try Conversation(.object(["id": .string("offline-session"), "workspaceId": .string("w"), "title": .string("离线")]))
        let scope = ComposerScope()
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
            drafts: drafts, isCurrent: { scope.current })
        await state.start()
        let controller = ConversationViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 375, height: 812); controller.view.layoutIfNeeded()
        let input = try XCTUnwrap(find(controller.view, id: "conversation.input") as? UITextView)
        let send = try XCTUnwrap(find(controller.view, id: "conversation.send") as? UIButton)
        let insert = try XCTUnwrap(find(controller.view, id: "conversation.insert") as? UIButton)
        input.insertText("断线时保留的草稿")
        XCTAssertTrue(send.isEnabled)
        scope.current = false
        NotificationCenter.default.post(name: .environmentChanged, object: nil)
        XCTAssertFalse(send.isEnabled); XCTAssertFalse(insert.isEnabled)
        let offline = descendants(controller.view).compactMap { $0 as? UILabel }.first { $0.text == "目标尚未连接，草稿保留在这里。" }
        XCTAssertEqual(offline?.isHidden, false)
        XCTAssertEqual(state.text, "断线时保留的草稿")
        let menu = try XCTUnwrap(controller.navigationItem.rightBarButtonItem?.menu)
        let settings = try XCTUnwrap(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "模型与权限" })
        XCTAssertTrue(settings.attributes.contains(.disabled))
        XCTAssertNotNil(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "复制已加载的消息" && !$0.attributes.contains(.disabled) })
        state.stopObserving()
    }

    func testChatFirstShownOfflineShowsSavedDraftAndKeepsItUntouched() async throws {
        let gateway = ComposerGateway()
        let drafts = DraftStore(files: MemoryDraftFiles())
        let binding = BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString)
        let conversation = try Conversation(.object(["id": .string("offline-first"), "workspaceId": .string("w"), "title": .string("离线打开")]))
        let key = DraftKey(bindingID: binding, mode: "coding", sessionId: "offline-first")
        try await drafts.edit(key, text: "上次保存的草稿", inputItems: [])
        let scope = ComposerScope(); scope.current = false
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
                                      binding: binding, drafts: drafts, isCurrent: { scope.current })
        let controller = ConversationViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 375, height: 812); controller.view.layoutIfNeeded()
        let input = try XCTUnwrap(find(controller.view, id: "conversation.input") as? UITextView)
        let send = try XCTUnwrap(find(controller.view, id: "conversation.send") as? UIButton)
        XCTAssertFalse(input.isEditable, "Typing waits until the saved draft is shown")
        await state.start()
        XCTAssertTrue(state.draftLoaded)
        XCTAssertEqual(input.text, "上次保存的草稿")
        XCTAssertTrue(input.isEditable)
        XCTAssertFalse(send.isEnabled, "Sending needs the connection")
        state.stopObserving()
        await settle()
        let saved = try await drafts.load(key)
        XCTAssertEqual(saved.text, "上次保存的草稿")
        let commands = await gateway.commands
        XCTAssertTrue(commands.isEmpty, "No subscription or history read without the connection")
    }

    func testUncertainSendKeepsButtonEnabledWithWarningAndNoRecheckGate() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        fixture.input.insertText("结果未知")
        fixture.send.sendActions(for: .primaryActionTriggered)
        try await eventually { await fixture.gateway.sentTexts.count == 1 }
        await fixture.gateway.cancelPending()
        try await eventually { fixture.state.submission?.status == .uncertain && !fixture.state.sending }
        XCTAssertTrue(fixture.send.isEnabled, "Android keeps sending available after an uncertain result")
        let status = descendants(fixture.controller.view).compactMap { $0 as? UILabel }.first { $0.text?.contains(RemoteErrorText.uncertainSendText) == true }
        XCTAssertEqual(status?.isHidden, false)
        let menu = try XCTUnwrap(fixture.controller.navigationItem.rightBarButtonItem?.menu)
        XCTAssertNil(menu.children.compactMap { $0 as? UIAction }.first { $0.title == "核对后重新允许发送" })
    }

    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }

    private func dispatchCommandReturn(_ controller: ConversationViewController) throws {
        let command = try XCTUnwrap(controller.keyCommands?.first {
            $0.input == "\r" && $0.modifierFlags == .command
        })
        XCTAssertFalse(command.title.isEmpty, "The hardware keyboard command must be discoverable")
        let action = try XCTUnwrap(command.action)
        XCTAssertTrue(UIApplication.shared.sendAction(action, to: controller, from: command, for: nil))
    }

    private func makeFixture() async throws -> ComposerFixture {
        let gateway = ComposerGateway()
        let drafts = DraftStore(files: MemoryDraftFiles())
        let suite = "com.mycodex.mobile.composer-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let conversation = try Conversation(.object([
            "id": .string("composer-session"), "workspaceId": .string("composer-workspace"), "title": .string("输入验证")
        ]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding),
            conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
            drafts: drafts, preferences: LocalPreferences(defaults: defaults), isCurrent: { true })
        await state.start()
        let controller = ConversationViewController(state: state)
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 375, height: 812)
        controller.view.layoutIfNeeded()
        let input = try XCTUnwrap(find(controller.view, id: "conversation.input") as? UITextView)
        let send = try XCTUnwrap(find(controller.view, id: "conversation.send") as? UIButton)
        XCTAssertTrue(input.delegate === controller)
        return ComposerFixture(controller: controller, state: state, drafts: drafts, gateway: gateway,
                               input: input, send: send, defaults: defaults, suite: suite)
    }

    private func find(_ view: UIView, id: String) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        return view.subviews.lazy.compactMap { self.find($0, id: id) }.first
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<200 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Composer did not reach the expected state", file: file, line: line)
        throw TransportError.timeout
    }
}

@MainActor
private struct ComposerFixture {
    let controller: ConversationViewController
    let state: ConversationState
    let drafts: DraftStore
    let gateway: ComposerGateway
    let input: UITextView
    let send: UIButton
    let defaults: UserDefaults
    let suite: String
    func close() {
        input.unmarkText()
        state.stopObserving()
        defaults.removePersistentDomain(forName: suite)
        Task { await gateway.cancelPending() }
    }
}

private actor ComposerGateway: RemoteGateway {
    private(set) var sentTexts: [String] = []
    private(set) var commands: [String] = []
    private var pending: CheckedContinuation<Void, any Error>?
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command.type)
        switch command.type {
        case "host.capabilities.get":
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object([
                "capabilities": .array([.string("conversation.messages.pagination.v1")])
            ]))
        case "coding.messages.list":
            return RemoteEvent(eventType: "coding.messages.list.result", payload: .object([
                "messages": .array([]), "generating": .bool(false)
            ]))
        case "coding.message.send":
            sentTexts.append(command.payload["text"].stringValue ?? "")
            guard pending == nil else { throw TransportError.queueFull }
            try await withCheckedThrowingContinuation { pending = $0 }
            return RemoteEvent(eventType: "coding.message.accepted", payload: .object(["accepted": .bool(true)]))
        default:
            throw TransportError.remote("unsupported_command")
        }
    }
    func accept() { pending?.resume(); pending = nil }
    func cancelPending() { pending?.resume(throwing: TransportError.cancelled); pending = nil }
    func events() -> AsyncStream<RemoteEvent> { commands.append("events"); return AsyncStream { $0.finish() } }
}

@MainActor
private final class ComposerScope { var current = true }
