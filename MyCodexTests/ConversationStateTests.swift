import XCTest
@testable import MyCodex

@MainActor
final class ConversationStateTests: XCTestCase {
    func testSlowInitialReadCannotOverwriteNewEditing() async throws {
        let files = ConversationMemoryFiles()
        let (state, drafts) = try makeState(files: files, gateway: SendGateway())
        try await drafts.edit(state.key, text: "旧草稿", inputItems: [])
        files.pauseNextRead()
        let start = Task { await state.start() }
        while !files.readStarted { await Task.yield() }
        state.edit(text: "刚输入的新草稿")
        files.resumeRead()
        await start.value
        XCTAssertEqual(state.text, "刚输入的新草稿")
        state.stopObserving()
    }
    func testDoubleSendAndNewerInputDuringAcceptedSubmission() async throws {
        let gateway = SendGateway()
        let (state, drafts) = try makeState(files: ConversationMemoryFiles(), gateway: gateway)
        state.edit(text: "第一次输入")
        let send = Task { await state.send() }
        while await gateway.sends == 0 { await Task.yield() }
        await state.send()
        state.edit(text: "等待时继续输入")
        await gateway.finish(.success(()))
        await send.value
        assertCount( await gateway.sends, 1)
        XCTAssertEqual(state.text, "等待时继续输入")
        let saved = try await drafts.load(state.key)
        XCTAssertEqual(saved.text, "等待时继续输入")
        XCTAssertEqual(saved.submission?.status, .accepted)
        state.stopObserving()
    }
    func testOldAcceptanceSettlesItsDraftWithoutReplacingAnotherTargetsTasks() async throws {
        let gateway = SendGateway()
        let scope = StateScope()
        let (state, drafts) = try makeState(files: ConversationMemoryFiles(), gateway: gateway, isCurrent: { scope.current })
        let tracker = RemoteTaskTracker { _ in }
        state.taskTracker = tracker
        state.edit(text: "旧目标")
        let send = Task { await state.send() }
        while await gateway.sends == 0 { await Task.yield() }
        scope.current = false
        let other = BindingID(tenantId: "tenant", hostId: "other", deviceId: "device")
        tracker.track(binding: other, mode: .coding, session: "other", latestAssistant: nil)
        await gateway.finish(.success(()))
        await send.value
        let saved = try await drafts.load(state.key)
        XCTAssertEqual(saved.submission?.status, .accepted)
        XCTAssertEqual(tracker.binding, other)
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "other"))
        XCTAssertFalse(state.sending)
    }
    func testResponseLossKeepsUncertainDraftAndIdenticalResendReusesOperation() async throws {
        let gateway = SendGateway()
        let (state, drafts) = try makeState(files: ConversationMemoryFiles(), gateway: gateway)
        state.edit(text: "可能已经执行")
        let send = Task { await state.send() }
        while await gateway.sends == 0 { await Task.yield() }
        await gateway.finish(.failure(TransportError.network))
        await send.value
        XCTAssertEqual(state.errorText, RemoteErrorText.uncertainSendText)
        // A later read clears transient errors; the chat keeps showing the warning from the
        // uncertain submission itself (Android shows it while `draft.uncertainSend`).
        await state.refresh()
        XCTAssertEqual(state.submission?.status, .uncertain)
        XCTAssertEqual(state.text, "可能已经执行")
        assertCount(await gateway.sends, 1)
        let saved = try await drafts.load(state.key)
        XCTAssertEqual(saved.submission?.status, .uncertain)
        // Sending stays available (Android `CodingComposerState`); the same text is the same operation.
        let resend = Task { await state.send() }
        while await gateway.sends < 2 { await Task.yield() }
        await gateway.finish(.success(()))
        await resend.value
        let operations = await gateway.operations
        XCTAssertEqual(operations.count, 2)
        XCTAssertEqual(operations[0], operations[1], "The host applies the resent message at most once")
        XCTAssertEqual(state.submission?.status, .accepted)
        XCTAssertEqual(state.text, "")
        // A changed draft after an uncertain result is a new operation.
        state.edit(text: "另一条消息")
        let third = Task { await state.send() }
        while await gateway.sends < 3 { await Task.yield() }
        await gateway.finish(.failure(TransportError.network))
        await third.value
        state.edit(text: "改过的消息")
        let fourth = Task { await state.send() }
        while await gateway.sends < 4 { await Task.yield() }
        await gateway.finish(.success(()))
        await fourth.value
        let all = await gateway.operations
        XCTAssertNotEqual(all[2], all[3])
        XCTAssertNotEqual(all[2], all[0])
        state.stopObserving()
    }
    func testAcceptedSendStaysAcceptedWhenRecordingItLocallyFails() async throws {
        let files = ConversationMemoryFiles()
        let gateway = SendGateway()
        let (state, _) = try makeState(files: files, gateway: gateway)
        state.edit(text: "主机已经接受")
        let send = Task { await state.send() }
        while await gateway.sends == 0 { await Task.yield() }
        files.failWrites = true
        await gateway.finish(.success(()))
        await send.value
        XCTAssertEqual(state.submission?.status, .accepted, "Only the host decides; local storage cannot make it uncertain")
        XCTAssertEqual(state.text, "", "The sent text is cleared like Android `clearAccepted`")
        XCTAssertTrue(state.generating); XCTAssertTrue(state.awaitingStart)
        XCTAssertEqual(state.errorText?.hasPrefix("草稿未保存："), true)
        XCTAssertNotEqual(state.errorText, RemoteErrorText.uncertainSendText)
        files.failWrites = false
        state.stopObserving()
    }
    func testChatShownOfflineReadsSavedDraftAndFollowsReconnect() async throws {
        let old = HistoryGateway(), new = HistoryGateway()
        let files = ConversationMemoryFiles()
        let drafts = DraftStore(files: files)
        let conversation = try Conversation(.object(["id": .string("history"), "workspaceId": .string("workspace")]))
        let binding = BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString)
        let key = DraftKey(bindingID: binding, mode: "coding", sessionId: "history")
        try await drafts.edit(key, text: "离线前的草稿", inputItems: [])
        try await drafts.saveReadingAnchor(key, messageId: "u1")
        let scope = StateScope(); scope.current = false
        let state = ConversationState(repository: ConversationRepository(gateway: old, mode: .coding), conversation: conversation, mode: .coding,
            binding: binding, drafts: drafts, refreshDelay: .seconds(60), isCurrent: { scope.current })
        await state.start()
        XCTAssertTrue(state.draftLoaded, "The local draft does not need the target")
        XCTAssertEqual(state.text, "离线前的草稿")
        XCTAssertEqual(state.readingAnchor, "u1")
        let oldRequests = await old.requests
        XCTAssertTrue(oldRequests.isEmpty, "No history read while the target is not connected")
        // The same target reconnected: the chat adopts the new connection and keeps its draft.
        state.rebind(repository: ConversationRepository(gateway: new, mode: .coding), isCurrent: { true })
        for _ in 0..<400 where !state.loaded { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(state.loaded)
        let newRequests = await new.requests
        XCTAssertFalse(newRequests.isEmpty)
        XCTAssertEqual(state.text, "离线前的草稿")
        XCTAssertTrue(state.isCurrent())
        state.edit(text: "重连后继续输入")
        await new.emit(RemoteEvent(eventType: "coding.message.completed", payload: .object(["sessionId": .string("history")])))
        state.stopObserving()
        for _ in 0..<400 {
            if try await drafts.load(key).text == "重连后继续输入" { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let saved = try await drafts.load(key)
        XCTAssertEqual(saved.text, "重连后继续输入")
        XCTAssertEqual(saved.readingAnchor, "u1", "The reading position survives the offline visit")
    }
    func testFailedDraftPersistencePreventsWireSend() async throws {
        let files = ConversationMemoryFiles()
        let gateway = HistoryGateway()
        let (state, drafts) = try makeState(files: files, gateway: gateway)
        try await drafts.edit(state.key, text: "旧草稿", inputItems: [])
        await state.start()
        files.failWrites = true
        state.edit(text: "不能丢失")
        await waitUntil { state.errorText != nil }
        files.failWrites = false
        state.stopObserving()
        await state.send()
        let requests = await gateway.requests
        XCTAssertFalse(requests.contains("send"), "Never send the older saved text")
        XCTAssertEqual(state.text, "不能丢失")
        XCTAssertNotNil(state.errorText)
        state.stopObserving()
    }
    func testRejectedReadingPositionDoesNotBlockTheNextSave() async throws {
        let (state, drafts) = try makeState(files: ConversationMemoryFiles(), gateway: SendGateway())
        await state.start()
        state.followsTail = false
        state.readingAnchor = "first"
        state.readingOffset = .infinity // DraftStore rejects a non-finite offset.
        state.stopObserving()
        state.readingAnchor = "second"
        state.readingOffset = 17
        state.stopObserving()
        await waitUntil { try await drafts.load(state.key).readingAnchor == "second" }
        let saved = try await drafts.load(state.key)
        XCTAssertEqual(saved.readingOffset, 17)
    }
    func testBackgroundDuringFallbackCannotClearNewReadingPosition() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        state.followsTail = false
        state.readingAnchor = "missing"
        await gateway.onFallback {
            state.readingAnchor = "visible"
            state.readingOffset = 23
            state.stopObserving()
        }
        await state.refresh()
        XCTAssertEqual(state.readingAnchor, "visible")
        XCTAssertEqual(state.readingOffset, 23)
    }
    func testInvalidatedOlderCursorReloadsAroundReaderInsteadOfAskingUser() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.refresh()
        XCTAssertTrue(state.window.hasOlder)
        await gateway.setOlderError("history_changed")
        await state.refresh(direction: .older)
        XCTAssertNil(state.historyErrorText)
        let requests = await gateway.requests
        XCTAssertEqual(requests, ["latest", "older", "latest"], "Android reloads the latest page after history_changed")
        await gateway.setOlderError("invalid_cursor")
        await state.refresh(direction: .older)
        let again = await gateway.requests
        XCTAssertEqual(again.suffix(2), ["older", "latest"])
        await gateway.setOlderError("host_busy")
        await state.refresh(direction: .older)
        XCTAssertEqual(state.historyErrorText, "加载更早消息失败：host_busy", "Android names the read that failed")
        XCTAssertNil(state.errorText, "History reads do not replace send outcomes")
    }
    func testCompletedEventEndsGenerationAndAnswerEndsAwaitingStart() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        XCTAssertEqual(state.latestAssistantMessageID, "a1")
        state.edit(text: "新的任务")
        await state.send()
        XCTAssertTrue(state.generating); XCTAssertTrue(state.awaitingStart)
        // A new assistant answer means the accepted turn started even if the host omits `generating`.
        await gateway.setLatestAssistant("a2", generating: nil)
        await state.refresh()
        XCTAssertFalse(state.awaitingStart); XCTAssertTrue(state.generating)
        await gateway.emit(RemoteEvent(eventType: "coding.message.completed", payload: .object(["sessionId": .string("history")])))
        for _ in 0..<200 where state.generating { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertFalse(state.generating, "message.completed ends the run for hosts without a generating flag")
        state.stopObserving()
    }
    func testTurnNoticesAreScopedSafeAndHandOffToHistory() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        func notice(_ kind: String, _ id: String, session: String = "history", turn: String = "t") -> RemoteEvent {
            RemoteEvent(eventType: kind == "retrying" ? "coding.session.updated" : "coding.message.failed",
                        payload: .object(["sessionId": .string(session), "turnId": .string(turn),
                                          "noticeKind": .string(kind), "noticeId": .string(id),
                                          "noticeText": .string("private provider details")]))
        }
        await gateway.emit(notice("retrying", "r"))
        for _ in 0..<100 where state.turnNotice == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(state.turnNotice?.text.contains("重试") == true)
        await gateway.emit(notice("quota", "n1"))
        await gateway.emit(notice("interrupted", "other", session: "other"))
        for _ in 0..<100 where state.turnNotice?.id != "n1" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.turnNotice?.text, RemoteErrorText.text("turn_quota"))
        XCTAssertTrue(state.turnNotice?.text.contains("额度") == true)
        XCTAssertFalse(state.generating)
        await gateway.setFailureRow()
        await state.refresh()
        XCTAssertNil(state.turnNotice)
        await gateway.emit(notice("quota", "n1"))
        await gateway.emit(notice("interrupted", "n2", turn: "t2"))
        for _ in 0..<100 where state.turnNotice?.id != "n2" { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.turnNotice?.text, "当前响应已中断。")
        await gateway.emit(notice("quota", "n1"))
        await gateway.emit(RemoteEvent(eventType: "coding.session.updated", payload: .object(["sessionId": .string("history")])))
        try await Task.sleep(for: .milliseconds(20))
        XCTAssertEqual(state.turnNotice?.id, "n2")
        XCTAssertEqual(state.displayedMessages.filter { $0.id == "n1" && $0.author == "系统" }.count, 1)
        XCTAssertNil(RemoteErrorText.turnText("secret"))
    }
    func testDelayedFailureCannotOverrideNewRetryAndIdleAnswerClearsIt() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        let failure = RemoteEvent(eventType: "coding.message.failed", payload: .object([
            "sessionId": .string("history"), "turnId": .string("old"),
            "noticeKind": .string("quota"), "noticeId": .string("n1")
        ]))
        await gateway.emit(failure)
        for _ in 0..<100 where state.turnNotice == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.turnNotice?.id, "n1")
        // A host that retries calls the turn running.
        await gateway.setLatestAssistant("a1", generating: true)
        await gateway.emit(RemoteEvent(eventType: "coding.session.updated", payload: .object([
            "sessionId": .string("history"), "turnId": .string("turn-a2"), "turnStarted": .bool(true)
        ])))
        await gateway.emit(RemoteEvent(eventType: "coding.session.updated", payload: .object([
            "sessionId": .string("history"), "turnId": .string("turn-a2"),
            "noticeKind": .string("retrying"), "noticeId": .string("r")
        ])))
        await gateway.emit(failure)
        for _ in 0..<100 where state.turnNotice?.id != "r" { try await Task.sleep(for: .milliseconds(5)) }
        await state.refresh()
        XCTAssertEqual(state.turnNotice?.id, "r")
        await gateway.setLatestAssistant("a2", generating: false)
        await state.refresh()
        XCTAssertNil(state.turnNotice)
        XCTAssertFalse(state.generating)
    }
    func testFailureSavedAfterTheNextSendCannotEndThatSend() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        await gateway.emit(RemoteEvent(eventType: "coding.message.failed", payload: .object([
            "sessionId": .string("history"), "turnId": .string("t"),
            "noticeKind": .string("quota"), "noticeId": .string("n1")
        ])))
        for _ in 0..<100 where state.turnNotice == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(state.turnNotice?.id, "n1")
        state.edit(text: "下一轮")
        await state.send()
        await gateway.setFailureRow()
        await state.refresh()
        XCTAssertTrue(state.awaitingStart)
        XCTAssertTrue(state.generating)
    }
    func testMissedFailureBeforeFirstReplyEndsAwaitingStartAndRetryNotice() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        state.edit(text: "会失败的消息")
        await state.send()
        XCTAssertTrue(state.awaitingStart)
        await gateway.emit(RemoteEvent(eventType: "coding.session.updated", payload: .object([
            "sessionId": .string("history"), "turnId": .string("t"),
            "noticeKind": .string("retrying"), "noticeId": .string("retry")
        ])))
        for _ in 0..<100 where state.turnNotice == nil { try await Task.sleep(for: .milliseconds(5)) }
        XCTAssertNotNil(state.turnNotice)
        await gateway.setFailureRow()
        await state.refresh()
        XCTAssertFalse(state.awaitingStart)
        XCTAssertFalse(state.generating)
        XCTAssertNil(state.turnNotice)
        state.edit(text: "下一轮")
        await state.send()
        await state.refresh()
        XCTAssertTrue(state.awaitingStart, "The previous failure must not finish a new turn")
    }

    /// A 9.0.0 host lists no row for a turn that failed before its first reply.
    func testStartedTurnThatLeftNothingInTheHistoryIsOverOnceTheHostIsIdle() async throws {
        for mode in ["start", "steer"] {
            let gateway = HistoryGateway()
            await gateway.setDispatchMode(mode)
            let state = try makeHistoryState(gateway)
            await state.start()
            // The app leaves while the message is sent, and misses the failure.
            await gateway.onSend { state.stopObserving() }
            state.edit(text: "没有回复就失败")
            await state.send()
            XCTAssertTrue(state.generating, mode)
            XCTAssertTrue(state.awaitingStart, mode)
            await state.start()
            XCTAssertFalse(state.generating, mode)
            XCTAssertFalse(state.awaitingStart, mode)
            state.stopObserving()
        }
        // A queued message has no turn yet, so the idle history before it says nothing.
        let gateway = HistoryGateway()
        await gateway.setDispatchMode("queue")
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        state.edit(text: "排队")
        await state.send()
        await state.refresh()
        XCTAssertTrue(state.awaitingStart)
        XCTAssertTrue(state.generating)
    }
    func testReadStartedBeforeTheReceiptCannotEndTheNewTurn() async throws {
        let gateway = HistoryGateway()
        await gateway.setDispatchMode("start")
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        await gateway.holdNextRead()
        let read = Task { await state.refresh() }
        for _ in 0..<200 { if await gateway.isHoldingRead { break }; try await Task.sleep(for: .milliseconds(5)) }
        let holding = await gateway.isHoldingRead
        XCTAssertTrue(holding)
        await gateway.setLatestAssistant("a1", generating: true)
        state.edit(text: "新任务")
        let send = Task { await state.send() }
        await waitUntil { state.awaitingStart }
        await gateway.releaseRead(generating: false)
        await read.value
        XCTAssertTrue(state.generating, "The idle page was asked for before the turn started")
        await send.value
        XCTAssertTrue(state.generating)
        XCTAssertFalse(state.awaitingStart)
    }
    func testNoticeOfAnotherTurnOrAFinishedRetryIsCleared() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        func event(_ type: String, _ turn: String, _ kind: String? = nil) -> RemoteEvent {
            var payload: [String: JSONValue] = ["sessionId": .string("history"), "turnId": .string(turn)]
            if let kind { payload["noticeKind"] = .string(kind); payload["noticeId"] = .string(turn + kind) }
            return RemoteEvent(eventType: "coding." + type, payload: .object(payload))
        }
        await gateway.emit(event("message.failed", "one"))
        await waitUntil { state.turnNotice?.kind == "legacy" }
        // Late news of the failed turn keeps its notice; the next turn clears it.
        await gateway.emit(event("session.updated", "one"))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(state.turnNotice?.kind, "legacy")
        await gateway.emit(event("session.updated", "two"))
        await waitUntil { state.turnNotice == nil }
        await gateway.emit(event("session.updated", "two", "retrying"))
        await waitUntil { state.turnNotice?.kind == "retrying" }
        await gateway.emit(event("session.updated", "two"))
        await waitUntil { state.turnNotice == nil }
    }

    func testNoticesEndWithWhatTheHistorySaysAfterMissedEvents() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        func event(_ type: String, _ turn: String, _ kind: String? = nil) -> RemoteEvent {
            var payload: [String: JSONValue] = ["sessionId": .string("history"), "turnId": .string(turn)]
            if let kind { payload["noticeKind"] = .string(kind) }
            return RemoteEvent(eventType: "coding." + type, payload: .object(payload))
        }
        // The turn ended without an answer.
        await gateway.emit(event("session.updated", "one", "retrying"))
        await waitUntil { state.turnNotice?.kind == "retrying" }
        await state.refresh()
        XCTAssertNil(state.turnNotice)
        // An old host can still call the failed turn running for a moment.
        await gateway.emit(event("message.failed", "turn-a2"))
        await waitUntil { state.turnNotice?.kind == "legacy" }
        await gateway.setLatestAssistant("a2", generating: true)
        await state.refresh()
        XCTAssertEqual(state.turnNotice?.kind, "legacy")
        await gateway.setLatestAssistant("a3", generating: true)
        await state.refresh()
        XCTAssertNil(state.turnNotice)
    }
    func testQueuedStatusLastsUntilTheLastQueuedMessageIsTakenUp() async throws {
        let gateway = HistoryGateway()
        await gateway.setDispatchMode("queue")
        await gateway.setLatestAssistant("a1", generating: true)
        let state = try makeHistoryState(gateway)
        await state.start()
        defer { state.stopObserving() }
        func end(_ turn: String) -> RemoteEvent {
            RemoteEvent(eventType: "coding.message.completed", payload: .object(["sessionId": .string("history"), "turnId": .string(turn)]))
        }
        func send(_ text: String) async { state.edit(text: text); await state.send() }
        await send("一"); await send("二")
        XCTAssertEqual(state.status, "消息已排队")
        await gateway.emit(end("one"))
        await waitUntil { !state.generating }
        XCTAssertEqual(state.status, "消息已排队", "The second message still waits for the first")
        await gateway.emit(end("two"))
        await waitUntil { state.status.isEmpty }

        // Both turns ended while the phone was away.
        await state.refresh()
        await send("三")
        XCTAssertEqual(state.status, "消息已排队")
        await gateway.setLatestAssistant("a2", generating: false)
        await state.refresh()
        XCTAssertEqual(state.status, "")

        // The running turn ended before the host's answer arrived.
        await gateway.setLatestAssistant("a2", generating: true)
        await state.refresh()
        await gateway.setFailTurnDuringSend(true)
        await send("四")
        XCTAssertEqual(state.status, "")
        await gateway.setFailTurnDuringSend(false)

        await send("五")
        XCTAssertEqual(state.status, "消息已排队")
        await gateway.emit(RemoteEvent(eventType: "coding.session.history.changed", payload: .object(["sessionId": .string("history")])))
        await waitUntil { state.status.isEmpty }
    }

    func testTurnEndArrivingBeforeAcceptanceDoesNotLeaveChatRunning() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        await state.start()
        await gateway.setFailTurnDuringSend(true)
        state.edit(text: "立即失败的任务")
        await state.send()
        XCTAssertEqual(state.submission?.status, .accepted)
        XCTAssertFalse(state.generating, "A message.failed handled before acceptance must not be overwritten")
        XCTAssertFalse(state.awaitingStart)
        state.stopObserving()
    }
    func testTrackerCanConfirmPreviousAnswerBeforeChatReceivesIt() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        let tracker = RemoteTaskTracker { _ in }
        state.taskTracker = tracker
        await state.start()
        defer { state.stopObserving() }
        tracker.track(binding: state.key.bindingID, mode: .coding, session: "history", latestAssistant: "a1")
        let prior = RemoteEvent(eventType: "coding.message.completed", payload: .object([
            "sessionId": .string("history"), "turnId": .string("turn-a2")
        ]))
        XCTAssertEqual(tracker.observe(prior), .completed)
        await gateway.setLatestAssistant("a2", generating: false)
        state.edit(text: "下一轮")
        await state.send()
        XCTAssertTrue(state.generating)
        XCTAssertTrue(state.awaitingStart)
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "history"))
    }

    func testReconnectedAnswerProtectsTheNextSendFromLateTerminalEvents() async throws {
        let gateway = HistoryGateway()
        let state = try makeHistoryState(gateway)
        let tracker = RemoteTaskTracker { _ in }
        state.taskTracker = tracker
        await state.start()
        defer { state.stopObserving() }
        state.edit(text: "第一轮")
        await state.send()
        state.stopObserving()
        await gateway.setLatestAssistant("a2", generating: false)
        await state.start()
        XCTAssertFalse(state.generating)
        let olderTask = try XCTUnwrap(tracker.entries.values.first?.id)
        state.edit(text: "第二轮")
        await state.send()
        let newerTask = try XCTUnwrap(tracker.entries.values.first?.id)
        XCTAssertNotEqual(olderTask, newerTask)
        for type in ["coding.message.completed", "coding.message.failed"] {
            let late = RemoteEvent(eventType: type, payload: .object([
                "sessionId": .string("history"), "turnId": .string("turn-a2")
            ]))
            await gateway.emit(late)
            XCTAssertEqual(tracker.observe(late), .ignore)
        }
        XCTAssertEqual(tracker.entries.values.first?.id, newerTask)
        await gateway.emit(RemoteEvent(eventType: "coding.session.updated", payload: .object([
            "sessionId": .string("history"), "turnId": .string("next"), "noticeKind": .string("retrying")
        ])))
        await waitUntil { state.turnNotice?.turnID == "next" }
        XCTAssertTrue(state.generating)
        XCTAssertTrue(state.awaitingStart)
        await gateway.emit(RemoteEvent(eventType: "coding.message.completed", payload: .object([
            "sessionId": .string("history"), "turnId": .string("next")
        ])))
        await waitUntil { !state.generating }
    }
    private func makeHistoryState(_ gateway: HistoryGateway) throws -> ConversationState {
        let conversation = try Conversation(.object(["id": .string("history"), "workspaceId": .string("workspace")]))
        return ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
            drafts: DraftStore(files: ConversationMemoryFiles()), refreshDelay: .seconds(60), isCurrent: { true })
    }
    private func makeState(files: ConversationMemoryFiles, gateway: any RemoteGateway,
                           isCurrent: @escaping @MainActor () -> Bool = { true }) throws -> (ConversationState, DraftStore) {
        let drafts = DraftStore(files: files)
        let conversation = try Conversation(.object(["id": .string("session"), "title": .string("测试"), "workspaceId": .string("workspace")]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString), drafts: drafts, isCurrent: isCurrent)
        return (state, drafts)
    }
    private func assertCount(_ awaitValue: Int, _ expected: Int, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(awaitValue, expected, file: file, line: line)
    }
}

@MainActor
private final class StateScope { var current = true }

private actor SendGateway: RemoteGateway {
    private(set) var sends = 0
    private(set) var operations: [String] = []
    private var pending: CheckedContinuation<Void, any Error>?
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" { return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])])) }
        if command.type == "coding.messages.list" { return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(["messages": .array([]), "generating": .bool(false)])) }
        if command.type == "coding.message.send" {
            sends += 1; operations.append(command.operationID ?? "")
            try await withCheckedThrowingContinuation { pending = $0 }
            return RemoteEvent(eventType: "coding.message.accepted", payload: .object(["accepted": .bool(true)]))
        }
        throw TransportError.remote("unsupported_command")
    }
    func finish(_ result: Result<Void, any Error>) { pending?.resume(with: result); pending = nil }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}

private final class ConversationMemoryFiles: DraftFileStore, @unchecked Sendable {
    private let lock = NSLock()
    private var data: [DraftKey: Data] = [:]
    private var pause = false
    private var started = false
    private var fail = false
    private let semaphore = DispatchSemaphore(value: 0)
    var failWrites: Bool { get { lock.withLock { fail } } set { lock.withLock { fail = newValue } } }
    var readStarted: Bool { lock.withLock { started } }
    func pauseNextRead() { lock.withLock { pause = true; started = false } }
    func resumeRead() { semaphore.signal() }
    func read(_ key: DraftKey) throws -> Data? {
        let shouldPause = lock.withLock { let value = pause; pause = false; if value { started = true }; return value }
        if shouldPause { semaphore.wait() }
        return lock.withLock { data[key] }
    }
    func write(_ value: Data, for key: DraftKey) throws {
        try lock.withLock { if fail { throw PersistenceError.protectionUnavailable }; data[key] = value }
    }
    func removeAll(bindingID: BindingID) { lock.withLock { data = data.filter { $0.key.bindingID != bindingID } } }
}

private actor HistoryGateway: RemoteGateway {
    private(set) var requests: [String] = []
    private var olderError: String?
    private var fallback: (@MainActor @Sendable () -> Void)?
    func onFallback(_ action: @escaping @MainActor @Sendable () -> Void) { fallback = action }
    private var latestAssistant = "a1"
    private var generating: Bool? = false
    private var streams: [AsyncStream<RemoteEvent>.Continuation] = []
    private var failureRow = false
    func setFailureRow() { failureRow = true }
    private var dispatchMode: String?
    func setDispatchMode(_ value: String) { dispatchMode = value }
    private var sending: (@MainActor @Sendable () -> Void)?
    func onSend(_ action: @escaping @MainActor @Sendable () -> Void) { sending = action }
    private var holdsNextRead = false
    private var heldRead: CheckedContinuation<Bool, Never>?
    var isHoldingRead: Bool { heldRead != nil }
    func holdNextRead() { holdsNextRead = true }
    func releaseRead(generating: Bool) { heldRead?.resume(returning: generating); heldRead = nil }
    private var failTurnDuringSend = false
    func setFailTurnDuringSend(_ value: Bool) { failTurnDuringSend = value }
    func setOlderError(_ code: String?) { olderError = code }
    func setLatestAssistant(_ id: String, generating: Bool?) { latestAssistant = id; self.generating = generating }
    func emit(_ event: RemoteEvent) { streams.forEach { $0.yield(event) } }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { streams.append($0) } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        switch command.type {
        case "host.capabilities.get":
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        case "coding.messages.list":
            if command.payload["beforeCursor"].stringValue != nil {
                requests.append("older")
                if let olderError { return RemoteEvent(eventType: "remote.error", errorCode: olderError) }
            } else { requests.append("latest") }
            var payload: [String: JSONValue] = ["messages": .array([
                .object(["id": .string("u1"), "role": .string("user"), "content": .string("问题")]),
                .object(["id": .string(latestAssistant), "role": .string("assistant"),
                         "turnId": .string("turn-" + latestAssistant), "content": .string("回答")])]),
                "hasOlder": .bool(true), "olderCursor": .string("older"), "tailConnected": .bool(true), "historyRevision": .string("r")]
            if failureRow {
                let notice: JSONValue = .object(["id": .string("n1"), "role": .string("system"),
                                                 "turnId": .string("t"), "noticeKind": .string("quota"), "content": .string("额度已用完")])
                payload["messages"] = .array((payload["messages"]?.arrayValue ?? []) + [notice])
            }
            if let fallback {
                if command.payload["anchorMessageId"].stringValue != nil {
                    payload["anchorFound"] = .bool(false)
                } else {
                    self.fallback = nil
                    await fallback()
                }
            }
            if let generating { payload["generating"] = .bool(generating) }
            if holdsNextRead {
                holdsNextRead = false
                payload["generating"] = .bool(await withCheckedContinuation { heldRead = $0 })
            }
            return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(payload))
        case "coding.message.send":
            requests.append("send")
            if let sending { await sending() }
            if failTurnDuringSend {
                emit(RemoteEvent(eventType: "coding.message.failed", payload: .object(["sessionId": .string("history")])))
                // Let the chat's event task handle the failure before the acceptance arrives.
                try await Task.sleep(for: .milliseconds(80))
            }
            var receipt: [String: JSONValue] = ["accepted": .bool(true)]
            if let dispatchMode { receipt["dispatchMode"] = .string(dispatchMode) }
            return RemoteEvent(eventType: "coding.message.accepted", payload: .object(receipt))
        default:
            throw TransportError.remote("unsupported_command")
        }
    }
}
