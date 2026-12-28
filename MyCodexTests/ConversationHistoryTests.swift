import UIKit
import XCTest
@testable import MyCodex

/// Android `CodingConversationController` behaviour: sent messages show at once and settle by the
/// host history, reads continue while VoiceOver focus sits on a message, and failed reads name
/// what failed.
@MainActor
final class ConversationHistoryTests: XCTestCase {
    // MARK: Messages sent from this phone

    func testSentMessageShowsAtOnceAndTheHostMessageReplacesIt() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        await host.configure(listsSentMessages: false, holdSends: true)
        state.edit(text: "  新的问题\n")
        let send = Task { await state.send() }
        try await eventually { await host.waitingForSend }
        let local = try XCTUnwrap(state.displayedMessages.last)
        XCTAssertTrue(local.isLocal)
        XCTAssertEqual(local.role, "user"); XCTAssertEqual(local.author, "我")
        XCTAssertEqual(local.content, "新的问题", "Android shows the trimmed text that is sent")
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", local.id])
        XCTAssertTrue(state.editorLocked, "Android locks the input while sending")
        await host.releaseSend()
        await send.value
        XCTAssertFalse(state.editorLocked)
        XCTAssertEqual(state.submission?.status, .accepted)

        await state.refresh()
        XCTAssertEqual(state.displayedMessages.last?.id, local.id, "Accepted but not listed yet: the local message stays")
        await host.append("u2", "user", "新的问题")
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "u2"], "The host message takes its place")
    }

    func testRefusedSendRemovesTheLocalMessageAndReportsTheFailure() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        await host.configure(sendResult: .refuse("operation_conflict"), holdSends: true)
        state.edit(text: "主机会拒绝")
        let send = Task { await state.send() }
        try await eventually { await host.waitingForSend }
        XCTAssertEqual(state.displayedMessages.last?.isLocal, true)
        await host.releaseSend()
        await send.value
        XCTAssertFalse(state.displayedMessages.contains { $0.isLocal })
        XCTAssertEqual(state.errorText, "发送失败：电脑记录的操作内容不同。请刷新会话并核对当前状态。")
        XCTAssertEqual(state.text, "主机会拒绝", "The draft stays for editing")
    }

    func testUncertainSendKeepsItsMessageUntilTheHistoryListsIt() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        await host.configure(sendResult: .lose)
        state.edit(text: "可能已发出")
        await state.send()
        let local = try XCTUnwrap(state.displayedMessages.last)
        XCTAssertTrue(local.isLocal)
        XCTAssertEqual(state.errorText, RemoteErrorText.uncertainSendText)
        XCTAssertEqual(state.submission?.status, .uncertain)
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.last?.id, local.id, "An uncertain send stays until the history shows it")
        XCTAssertEqual(state.errorText, RemoteErrorText.uncertainSendText, "A read does not hide the send outcome")

        await host.append("u2", "user", "可能已发出")
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "u2"])
        XCTAssertEqual(state.submission?.status, .accepted, "The history confirmed it, so it landed")
        XCTAssertEqual(state.text, "", "What was sent leaves the draft")
        XCTAssertNil(state.errorText)
        let saved = try await state.drafts.load(state.key)
        XCTAssertEqual(saved.text, ""); XCTAssertEqual(saved.submission?.status, .accepted)
    }

    func testUncertainSendIsShownAgainOnTheNextVisitAndConfirmedThere() async throws {
        let host = ChatHost()
        let drafts = DraftStore(files: MemoryDraftFiles())
        let first = try makeState(host, drafts: drafts)
        await first.refresh()
        await host.configure(sendResult: .lose)
        first.edit(text: "离开前未确认")
        await first.send()
        let saved = try await drafts.load(first.key)
        XCTAssertEqual(saved.submission?.position, HistoryPosition(afterMessageId: "a1"), "The send position is kept with the draft")

        let second = try makeState(host, drafts: drafts)
        await second.start()
        defer { second.stopObserving() }
        let restored = try XCTUnwrap(second.displayedMessages.last)
        XCTAssertTrue(restored.isLocal); XCTAssertEqual(restored.content, "离开前未确认")
        await host.append("u2", "user", "离开前未确认")
        await second.refresh()
        XCTAssertEqual(second.displayedMessages.map(\.id), ["u1", "a1", "u2"])
        XCTAssertEqual(second.submission?.status, .accepted)
        XCTAssertEqual(second.text, "")
    }

    func testEditingAwayFromAnUncertainSendDropsItsMessage() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        await host.configure(sendResult: .lose)
        state.edit(text: "结果未知")
        await state.send()
        XCTAssertEqual(state.displayedMessages.last?.isLocal, true)
        state.edit(text: "结果未知")
        XCTAssertEqual(state.displayedMessages.last?.isLocal, true, "The unchanged draft keeps it")
        state.edit(text: "改成别的内容")
        XCTAssertFalse(state.displayedMessages.contains { $0.isLocal }, "Android forgets an uncertain send once the draft changes")
    }

    func testIdenticalSecondMessageGetsItsOwnRow() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        state.edit(text: "同样的话")
        await state.send()
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "u2"])

        // The same words again are a new message, not the one already listed.
        await host.configure(listsSentMessages: false)
        state.edit(text: "同样的话")
        await state.send()
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.filter { $0.content == "同样的话" }.count, 2)
        XCTAssertEqual(state.displayedMessages.last?.isLocal, true)

        // Two identical messages before the host lists either keep separate rows and settle one each.
        state.edit(text: "同样的话")
        await state.send()
        let locals = state.displayedMessages.filter(\.isLocal)
        XCTAssertEqual(locals.count, 2)
        XCTAssertNotEqual(locals[0].id, locals[1].id)
        await host.append("u3", "user", "同样的话")
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.filter(\.isLocal).count, 1, "One host message confirms one local message")
        await host.append("u4", "user", "同样的话")
        await state.refresh()
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "u2", "u3", "u4"])
    }

    func testAttachmentOnlyMessageShowsItsNamesAndSettlesByTheNextUserMessage() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        await host.configure(holdSends: true)
        let skill = DraftInputItem(type: "skill", name: "合成技能", displayName: "合成技能显示名", path: "/synthetic/skills")
        state.edit(text: "", items: [skill])
        let send = Task { await state.send() }
        try await eventually { await host.waitingForSend }
        XCTAssertEqual(state.displayedMessages.last?.content, "合成技能", "Android names attachments by name or path")
        await host.releaseSend()
        await send.value
        await state.refresh()
        XCTAssertFalse(state.displayedMessages.contains { $0.isLocal }, "The host listed a new user message after it")
        XCTAssertEqual(state.displayedMessages.last?.content, "（仅引用）")
    }

    // MARK: Reading while VoiceOver focus sits on a message

    func testFocusedMessageDoesNotStopUpdates() async throws {
        let host = ChatHost()
        let state = try makeState(host, refreshDelay: .milliseconds(20))
        await state.start()
        defer { state.stopObserving() }
        state.protectedMessageIDs = ["a1"]
        await host.append("a2", "assistant", "新的回答")
        await host.configure(generating: true)
        let before = await host.listRequests
        await state.refresh()
        let after = await host.listRequests
        XCTAssertGreaterThan(after, before, "Android never blocks a read")
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "a2"])
        XCTAssertTrue(state.generating)

        // A page without the focused message keeps it on screen until the focus moves.
        await host.replaceMessages([("a3", "assistant", "改写后的历史")])
        await host.configure(generating: false)
        try await eventually { !state.generating }
        XCTAssertEqual(state.displayedMessages.map(\.id), ["u1", "a1", "a2"], "The focused message is not removed")
        state.protectedMessageIDs = []
        try await eventually { state.displayedMessages.map(\.id) == ["a3"] }
    }

    // MARK: Copy and failures

    func testCopyMarksTruncatedMessagesLikeAndroid() async throws {
        let host = ChatHost(messages: [ChatHost.message("u1", "user", "问题"),
                                       ChatHost.message("a1", "assistant", "开头", truncated: true)])
        let state = try makeState(host)
        await state.refresh()
        XCTAssertEqual(state.loadedMessagesText, "我: 问题\n\ncodex: 开头\n（以上仅为开头部分，不是完整内容。）")
    }

    func testFailedReadsNameWhatFailed() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await host.failLists("session_busy")
        await state.refresh()
        XCTAssertEqual(state.loadFailureText, "消息加载失败：会话正在处理其他请求，请稍后重试。", "No messages: the list shows the failure")
        XCTAssertNil(state.historyErrorText)

        await host.failLists(nil)
        await state.refresh()
        XCTAssertNil(state.loadFailureText); XCTAssertNil(state.historyErrorText)

        await host.failLists("session_busy")
        await state.refresh()
        XCTAssertEqual(state.historyErrorText, "消息刷新失败：会话正在处理其他请求，请稍后重试。")
        XCTAssertNil(state.loadFailureText)
        XCTAssertFalse(state.needsRetryLatest, "A background refresh does not offer 重试转到底部")

        await host.failLists(nil); await host.failOlderPages("host_busy")
        await state.refresh(direction: .older)
        XCTAssertEqual(state.historyErrorText, "加载更早消息失败：host_busy")

        await host.failLists("request_timeout")
        await state.goToLatest()
        XCTAssertEqual(state.historyErrorText, "转到底部失败：电脑没有及时响应，请稍后重试。")
        XCTAssertTrue(state.needsRetryLatest)
        XCTAssertNil(state.errorText, "History reads do not replace send outcomes")

        await host.failLists(nil)
        await state.retryLatest()
        XCTAssertFalse(state.needsRetryLatest)
        XCTAssertNil(state.historyErrorText)
        let reads = await host.listRequests
        await state.retryLatest()
        let unchanged = await host.listRequests
        XCTAssertEqual(unchanged, reads, "Nothing to retry")
    }

    func testGoingToTheLatestWaitsForARunningRead() async throws {
        let host = ChatHost()
        let state = try makeState(host)
        await state.refresh()
        state.followsTail = false
        await host.configure(holdNextList: true)
        let refresh = Task { await state.refresh() }
        try await eventually { await host.waitingForList }
        let latest = Task { await state.goToLatest() }
        try await eventually { state.followsTail }
        await host.releaseList()
        await refresh.value; await latest.value
        let reads = await host.listRequests
        XCTAssertEqual(reads, 3, "Android does not drop the request while another read runs")
    }

    // MARK: Insert sheet catalog

    func testCatalogInsertsEveryItemNotInsertedYetWithItsDisplayName() async throws {
        let repository = ConversationRepository(gateway: ChatHost(), mode: .coding)
        let catalog = AttachmentCatalogViewController(kind: .plugin, repository: repository, sessionID: "session", inserted: [])
        let received = InsertedItems()
        catalog.onInsert = { received.items.append($0) }
        let navigation = UINavigationController(rootViewController: UIViewController())
        navigation.pushViewController(catalog, animated: false)
        catalog.loadViewIfNeeded()
        XCTAssertEqual(catalog.navigationItem.rightBarButtonItem?.title, "关闭", "Android offers 关闭 on the catalog page too")
        try await eventually { catalog.tableView.numberOfRows(inSection: 0) == 1 }
        let index = IndexPath(row: 0, section: 0)
        let cell = catalog.tableView(catalog.tableView, cellForRowAt: index)
        let content = try XCTUnwrap(cell.contentConfiguration as? UIListContentConfiguration)
        XCTAssertEqual(content.text, "合成插件显示名")
        XCTAssertEqual(content.secondaryText, "未启用", "Android does not mark items the host has not installed")
        XCTAssertTrue(cell.accessibilityTraits.contains(.button))
        XCTAssertFalse(cell.accessibilityTraits.contains(.notEnabled))
        XCTAssertEqual(catalog.tableView(catalog.tableView, willSelectRowAt: index), index)
        catalog.tableView(catalog.tableView, didSelectRowAt: index)
        let item = try XCTUnwrap(received.items.first)
        XCTAssertEqual(item, DraftInputItem(type: "mention", name: "合成插件", displayName: "合成插件显示名", path: "/synthetic/plugins"))
        XCTAssertEqual(item.chipTitle, "插件 合成插件显示名")
        XCTAssertEqual(item.removeLabel, "移除插件 合成插件显示名")
    }

    // MARK: Helpers

    private func makeState(_ host: ChatHost, drafts: DraftStore = DraftStore(files: MemoryDraftFiles()),
                           refreshDelay: Duration = .seconds(60)) throws -> ConversationState {
        let conversation = try Conversation(.object(["id": .string("session"), "workspaceId": .string("workspace")]))
        let binding = BindingID(tenantId: "11111111-1111-4111-8111-111111111111", hostId: "22222222-2222-4222-8222-222222222222",
                                deviceId: "33333333-3333-4333-8333-333333333333")
        return ConversationState(repository: ConversationRepository(gateway: host, mode: .coding), conversation: conversation, mode: .coding,
                                 binding: binding, drafts: drafts, refreshDelay: refreshDelay, isCurrent: { true })
    }
    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<600 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition not met", file: file, line: line)
    }
}

@MainActor
private final class InsertedItems { var items: [DraftInputItem] = [] }

/// A synthetic host whose history, send results and timing the test controls.
private actor ChatHost: RemoteGateway {
    enum SendResult: Sendable { case accept, refuse(String), lose }
    private var messages: [JSONValue]
    private var generating = false
    private var listError: String?
    private var olderError: String?
    private var listsSentMessages = true
    private var sendResult = SendResult.accept
    private var holdSends = false
    private var holdNextList = false
    private var heldSend: CheckedContinuation<Void, Never>?
    private var heldList: CheckedContinuation<Void, Never>?
    private var nextUserMessage = 2
    private var streams: [AsyncStream<RemoteEvent>.Continuation] = []
    private(set) var listRequests = 0
    var waitingForSend: Bool { heldSend != nil }
    var waitingForList: Bool { heldList != nil }

    init(messages: [JSONValue] = [ChatHost.message("u1", "user", "问题"), ChatHost.message("a1", "assistant", "回答")]) {
        self.messages = messages
    }
    static func message(_ id: String, _ role: String, _ content: String, truncated: Bool = false) -> JSONValue {
        var value: [String: JSONValue] = ["id": .string(id), "role": .string(role), "content": .string(content)]
        if truncated {
            value["contentTruncated"] = .bool(true); value["contentUtf8ByteCount"] = .int(100_000); value["contentVersion"] = .string("v1")
        }
        return .object(value)
    }
    func configure(listsSentMessages: Bool? = nil, sendResult: SendResult? = nil, holdSends: Bool? = nil, generating: Bool? = nil,
                   holdNextList: Bool? = nil) {
        if let listsSentMessages { self.listsSentMessages = listsSentMessages }
        if let sendResult { self.sendResult = sendResult }
        if let holdSends { self.holdSends = holdSends }
        if let generating { self.generating = generating }
        if let holdNextList { self.holdNextList = holdNextList }
    }
    func failLists(_ code: String?) { listError = code }
    func failOlderPages(_ code: String?) { olderError = code }
    func append(_ id: String, _ role: String, _ content: String) {
        messages.append(Self.message(id, role, content))
        if role == "user", let number = Int(id.dropFirst()) { nextUserMessage = max(nextUserMessage, number + 1) }
    }
    func replaceMessages(_ values: [(String, String, String)]) { messages = values.map { Self.message($0.0, $0.1, $0.2) } }
    func releaseSend() { heldSend?.resume(); heldSend = nil }
    func releaseList() { heldList?.resume(); heldList = nil }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { streams.append($0) } }

    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        switch command.type {
        case "host.capabilities.get":
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        case "coding.messages.list":
            listRequests += 1
            if holdNextList {
                holdNextList = false
                await withCheckedContinuation { heldList = $0 }
            }
            if command.payload["beforeCursor"].stringValue != nil {
                if let olderError { throw TransportError.remote(olderError) }
                return page([Self.message("o1", "user", "更早的问题")], hasOlder: false, tailConnected: false)
            }
            if let listError { throw TransportError.remote(listError) }
            return page(messages, hasOlder: true, tailConnected: true)
        case "coding.message.send":
            if holdSends { await withCheckedContinuation { heldSend = $0 } }
            switch sendResult {
            case .accept:
                if listsSentMessages {
                    messages.append(Self.message("u\(nextUserMessage)", "user", command.payload["text"].stringValue ?? "（仅引用）"))
                    nextUserMessage += 1
                }
                return RemoteEvent(eventType: "coding.message.accepted", payload: .object(["accepted": .bool(true)]))
            case .refuse(let code): throw TransportError.remote(code)
            case .lose: throw TransportError.timeout
            }
        case "coding.attachments.plugins.list":
            return RemoteEvent(eventType: "coding.attachments.plugins.list.result", payload: .object(["plugins": .array([.object([
                "type": .string("mention"), "name": .string("合成插件"), "displayName": .string("合成插件显示名"),
                "path": .string("/synthetic/plugins"), "installed": .bool(false), "enabled": .bool(false)])])]))
        default:
            throw TransportError.remote("unsupported_command")
        }
    }
    private func page(_ values: [JSONValue], hasOlder: Bool, tailConnected: Bool) -> RemoteEvent {
        var payload: [String: JSONValue] = ["messages": .array(values), "hasOlder": .bool(hasOlder), "tailConnected": .bool(tailConnected),
                                            "historyRevision": .string("r"), "generating": .bool(generating)]
        if hasOlder { payload["olderCursor"] = .string("older") }
        return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(payload))
    }
}
