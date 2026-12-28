import XCTest
@testable import MyCodex

@MainActor
final class AuditConversationTests: XCTestCase {
    func testEditingDuringEventSubscriptionCannotBeReplacedByOlderStoredDraft() async throws {
        let gateway = AuditConversationGateway(holdFirstPage: false, holdEvents: true)
        let files = MemoryDraftFiles()
        let state = try makeState(gateway, files: files)
        try await state.drafts.edit(state.key, text: "原有草稿", inputItems: [])
        let start = Task { await state.start() }
        try await eventually { await gateway.waitingForEvents }
        files.failWrites = true
        state.edit(text: "订阅等待时的新输入")
        try await eventually { state.errorText != nil }
        await gateway.releaseEvents()
        await start.value
        XCTAssertEqual(state.text, "订阅等待时的新输入")
        files.failWrites = false
        state.stopObserving()
    }
    func testLateTitleAcknowledgementDoesNotClearNewerName() async throws {
        let store = DraftStore(files: MemoryDraftFiles())
        let key = DraftKey.title(bindingID: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
                                 mode: "coding", workspaceId: "project", sourceSessionId: "source")
        let original = try await store.saveTitle("已提交的分叉名称", key: key)
        try await store.saveTitle("用户后来输入的名称", key: key)
        try await store.clearTitle(key, matching: original)
        let newer = try await store.loadTitle(key)
        XCTAssertEqual(newer, "用户后来输入的名称")
        let latest = try await store.titleSnapshot(key)
        try await store.clearTitle(key, matching: latest)
        let accepted = try await store.loadTitle(key)
        XCTAssertEqual(accepted, "")
        try await store.saveTitle(original.text, key: key)
        try await store.clearTitle(key, matching: original)
        let sameNameLater = try await store.loadTitle(key)
        XCTAssertEqual(sameNameLater, original.text, "Same text with a later revision is a new edit")
    }
    func testStopInFlightBlocksAnotherStopAndNewTaskUntilOutcome() async throws {
        let gateway = AuditConversationGateway(holdFirstPage: false)
        let state = try makeState(gateway)
        state.edit(text: "停止结束后再提交")
        let stop = Task { await state.stopGeneration() }
        try await eventually { await gateway.waitingForStop }
        XCTAssertTrue(state.stopping)
        await state.stopGeneration()
        await state.send()
        let inFlight = await gateway.commands
        XCTAssertEqual(inFlight.filter { $0.type == "coding.session.stop" }.count, 1)
        XCTAssertFalse(inFlight.contains { $0.type == "coding.message.send" })
        await gateway.finishStop()
        await stop.value
        XCTAssertFalse(state.stopping)
        XCTAssertEqual(state.text, "停止结束后再提交")
    }
    func testNameDraftsPersistSeparatelyFromTaskSubmissionAndOtherTargets() async throws {
        let files = MemoryDraftFiles(), drafts = DraftStore(files: files)
        let binding = BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString)
        let create = DraftKey.title(bindingID: binding, mode: "coding", workspaceId: "project")
        let fork = DraftKey.title(bindingID: binding, mode: "coding", workspaceId: "project", sourceSessionId: "source")
        let office = DraftKey.title(bindingID: binding, mode: "office", workspaceId: "project")
        let task = DraftKey(bindingID: binding, mode: "coding", sessionId: "source")
        try await drafts.saveTitle("未完成的新会话名称", key: create)
        try await drafts.saveTitle("分叉名称", key: fork)
        try await drafts.edit(task, text: "未发送任务", inputItems: [])
        let restored = DraftStore(files: files)
        let restoredCreate = try await restored.loadTitle(create), restoredFork = try await restored.loadTitle(fork)
        let restoredOffice = try await restored.loadTitle(office), restoredTask = try await restored.load(task)
        XCTAssertEqual(restoredCreate, "未完成的新会话名称"); XCTAssertEqual(restoredFork, "分叉名称")
        XCTAssertEqual(restoredOffice, ""); XCTAssertEqual(restoredTask.text, "未发送任务")
        do { _ = try await restored.beginSubmission(create); XCTFail("A title is never a task submission") }
        catch { XCTAssertEqual(error as? PersistenceError, .corruptRecord) }
        try await restored.removeAll(bindingID: binding)
        let afterRemoval = DraftStore(files: files)
        let erased = try await afterRemoval.loadTitle(create)
        XCTAssertEqual(erased, "")
    }

    func testOldDraftKeyDecodesWithoutNewTitleFieldAndRetainsFilename() throws {
        let json = """
        {"bindingID":{"tenantId":"11111111-1111-1111-1111-111111111111","hostId":"22222222-2222-2222-2222-222222222222","deviceId":"33333333-3333-3333-3333-333333333333"},"mode":"coding","sessionId":"source"}
        """
        let old = try JSONDecoder().decode(DraftKey.self, from: Data(json.utf8))
        let current = DraftKey(bindingID: old.bindingID, mode: "coding", sessionId: "source")
        XCTAssertEqual(old, current)
        XCTAssertFalse(old.isTitle)
        XCTAssertEqual(old.filename, current.filename)
        XCTAssertEqual(old.filename, "107eb90064d12dd8c291ff1ed53207cf5ac485fc4077f485322aec40de13bf09.json", "Existing pre-audit draft files must remain discoverable")
        try old.validate()
    }
    func testAcceptedSendAfterLeavingPersistsWithoutRestartingPolling() async throws {
        let gateway = AuditConversationGateway(holdFirstPage: false)
        let state = try makeState(gateway)
        await state.start()
        state.edit(text: "离页前提交")
        let send = Task { await state.send() }
        try await eventually { await gateway.waitingForSend }
        state.stopObserving()
        await gateway.acceptSend()
        await send.value
        try await Task.sleep(for: .milliseconds(50))
        let reads = await gateway.commands.filter { $0.type == "coding.messages.list" }.count
        XCTAssertEqual(reads, 1)
        let saved = try await state.drafts.load(state.key)
        XCTAssertEqual(saved.submission?.status, .accepted)
        XCTAssertEqual(saved.text, "")
    }
    func testEventDuringSlowSnapshotTriggersFollowupReadAfterTimerExpires() async throws {
        let gateway = AuditConversationGateway()
        let state = try makeState(gateway)
        let start = Task { await state.start() }
        try await eventually { await gateway.waitingForPage }
        await gateway.emitChange()
        try await Task.sleep(for: .milliseconds(70))
        await gateway.releasePage()
        await start.value
        try await eventually { await gateway.commands.filter { $0.type == "coding.messages.list" }.count == 2 }
        state.stopObserving()
    }
    func testStoppingWhileInitialSnapshotWaitsCannotInstallLateObserver() async throws {
        let gateway = AuditConversationGateway()
        let state = try makeState(gateway)
        let first = Task { await state.start() }
        try await eventually { await gateway.waitingForPage }
        let before = await gateway.subscriptionCount
        XCTAssertEqual(before, 1, "Subscribe before the snapshot to retain events during the read")
        state.stopObserving()
        await state.start()
        await gateway.releasePage()
        await first.value
        let count = await gateway.subscriptionCount
        XCTAssertEqual(count, 2, "The stopped start must not create another stream after its late snapshot")
        try await eventually { await gateway.activeSubscriptions == 1 }
        state.stopObserving()
        try await eventually { await gateway.activeSubscriptions == 0 }
    }

    func testWorkspaceDeletionHonorsExplicitHistoryChoiceAndArchiveKeepsHistory() async throws {
        let gateway = AuditConversationGateway()
        let repository = ConversationRepository(gateway: gateway, mode: .coding)
        for value in [false, true] {
            _ = try await repository.workspaceOperation(action: "delete", workspace: "project", deleteLocalHistory: value)
            let command = await gateway.commands.last
            XCTAssertEqual(command?.payload["deleteLocalHistory"].boolValue, value)
        }
        _ = try await repository.workspaceOperation(action: "archive", workspace: "project", deleteLocalHistory: true)
        let command = await gateway.commands.last
        XCTAssertEqual(command?.payload["deleteLocalHistory"].boolValue, false)
    }

    func testBulkSubAgentDeletionReportsEachFailureAndNeverRetriesOrDeletesParent() async throws {
        let gateway = AuditConversationGateway()
        let parent = try Conversation(.object(["id": .string("parent"), "subAgents": .array([
            .object(["id": .string("ok"), "title": .string("成功子代理")]),
            .object(["id": .string("uncertain"), "title": .string("响应丢失")]),
            .object(["id": .string("rejected"), "title": .string("拒绝子代理")]),
            .object(["id": .string("ok"), "title": .string("重复引用")])])]))
        let result = try await ConversationRepository(gateway: gateway, mode: .coding).deleteSubAgents(of: parent)
        XCTAssertEqual(result.removed, ["ok"])
        XCTAssertEqual(result.failures.map(\.id), ["uncertain", "rejected"])
        let commands = await gateway.commands
        XCTAssertEqual(commands.map { $0.payload["sessionId"].stringValue }, ["ok", "uncertain", "rejected"])
        XCTAssertTrue(commands.allSatisfy { $0.payload["deleteLocalHistory"].boolValue == false })
    }

    func testSubAgentMetadataPreservesHostNameRoleAndKnownBranchKind() throws {
        let session = try Conversation(.object(["id": .string("child"), "title": .string("审查子任务"), "branchKind": .string("review"),
                                                "subAgentName": .string("审查者"), "subAgentRole": .string("代码审查")]))
        XCTAssertEqual(session.subAgentDisplayText, "审查者，代码审查，审核：审查子任务")
        XCTAssertEqual(session.metadata(), "审核")
        let unknown = try Conversation(.object(["id": .string("x"), "branchKind": .string("future")]))
        XCTAssertEqual(unknown.branchName, "主线", "Android shows unknown branch kinds as mainline")
    }
    func testSessionMetadataMatchesAndroidAgeBranchAndSubAgentCount() throws {
        let now = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-11-23T12:00:00Z"))
        let parent = try Conversation(.object(["id": .string("parent"), "createdAt": .string("2026-11-01T00:00:00Z"),
            "updatedAt": .string("2026-11-20T11:00:00Z"), "subAgentCount": .int(2)]))
        XCTAssertEqual(parent.metadata(now: now), "3天前，2 个子代理", "The usual branch is not named")
        let recent = try Conversation(.object(["id": .string("recent"), "branchKind": .string("fork"), "createdAt": .string("2026-11-23T09:30:00.000Z")]))
        XCTAssertEqual(recent.metadata(now: now), "2小时前，分叉")
        let fresh = try Conversation(.object(["id": .string("fresh"), "updatedAt": .string("2026-11-23T11:30:00Z"),
            "subAgents": .array([.object(["id": .string("child")])])]))
        XCTAssertEqual(fresh.metadata(now: now), "30分钟前，1 个子代理", "Nested sub-agents count when the host omits the total")
        XCTAssertEqual(try Conversation(.object(["id": .string("blank"), "title": .string("  ")])).title, "blank")
        for (time, text) in [("2026-11-23T11:59:01Z", "刚刚"), ("2026-11-23T12:00:40Z", "刚刚"), ("2026-11-23T11:59:00Z", "1分钟前"),
                             ("2026-11-23T11:00:01Z", "59分钟前"), ("2026-11-23T11:00:00Z", "1小时前"), ("2026-11-22T12:00:01Z", "23小时前"),
                             ("2026-11-22T12:00:00Z", "1天前"), ("昨天", "")] {
            let session = try Conversation(.object(["id": .string("s"), "updatedAt": .string(time)]))
            XCTAssertEqual(session.metadata(now: now), text, time)
        }
        XCTAssertEqual(try Conversation(.object(["id": .string("s")])).metadata(now: now), "", "Nothing to say: the row has no second line")
    }

    private func makeState(_ gateway: AuditConversationGateway, files: any DraftFileStore = MemoryDraftFiles()) throws -> ConversationState {
        ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding),
            conversation: try Conversation(.object(["id": .string("session")])), mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
            drafts: DraftStore(files: files), refreshDelay: .milliseconds(10), isCurrent: { true })
    }
    private func eventually(_ predicate: () async -> Bool) async throws {
        for _ in 0..<300 {
            if await predicate() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("The expected observation state was not reached")
        throw TransportError.timeout
    }
}

private actor AuditConversationGateway: RemoteGateway {
    private(set) var commands: [RemoteCommand] = []
    private(set) var subscriptionCount = 0
    private var subscriptions: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    var activeSubscriptions: Int { subscriptions.count }
    private var pageWait: CheckedContinuation<Void, Never>?
    private var holdFirstPage = true
    private var sendWait: CheckedContinuation<Void, Never>?
    private var eventsWait: CheckedContinuation<Void, Never>?
    private var holdEvents: Bool
    var waitingForEvents: Bool { eventsWait != nil }
    func releaseEvents() { holdEvents = false; eventsWait?.resume(); eventsWait = nil }
    private var stopWait: CheckedContinuation<Void, Never>?
    var waitingForStop: Bool { stopWait != nil }
    func finishStop() { stopWait?.resume(); stopWait = nil }
    var waitingForSend: Bool { sendWait != nil }
    init(holdFirstPage: Bool = true, holdEvents: Bool = false) { self.holdFirstPage = holdFirstPage; self.holdEvents = holdEvents }
    func acceptSend() { sendWait?.resume(); sendWait = nil }
    var waitingForPage: Bool { pageWait != nil }
    func releasePage() { pageWait?.resume(); pageWait = nil }
    func emitChange() {
        for continuation in subscriptions.values {
            continuation.yield(RemoteEvent(eventType: "coding.message.delta", payload: .object(["sessionId": .string("session")])))
        }
    }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        if command.type == "coding.session.stop" {
            await withCheckedContinuation { stopWait = $0 }
            return RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .bool(true)]))
        }
        if command.type == "coding.message.send" {
            await withCheckedContinuation { sendWait = $0 }
            return RemoteEvent(eventType: "coding.message.accepted", payload: .object(["accepted": .bool(true)]))
        }
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([])]))
        }
        if command.type == "coding.messages.list" {
            if holdFirstPage { holdFirstPage = false; await withCheckedContinuation { pageWait = $0 } }
            return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(["messages": .array([]), "generating": .bool(false)]))
        }
        if command.type.hasPrefix("coding.workspace.") {
            return RemoteEvent(eventType: "coding.workspace.operation.result", payload: .object(["removed": .bool(true)]))
        }
        if command.type == "coding.session.delete" {
            if command.payload["sessionId"].stringValue == "uncertain" { throw TransportError.timeout }
            return RemoteEvent(eventType: "coding.session.operation.result", payload: .object(["removed": .bool(command.payload["sessionId"].stringValue != "rejected")]))
        }
        throw TransportError.remote("unsupported_command")
    }
    func events() async -> AsyncStream<RemoteEvent> {
        if holdEvents { await withCheckedContinuation { eventsWait = $0 } }
        let id = UUID(); subscriptionCount += 1
        return AsyncStream { continuation in
            subscriptions[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscription(id) } }
        }
    }
    private func removeSubscription(_ id: UUID) { subscriptions.removeValue(forKey: id) }
}
