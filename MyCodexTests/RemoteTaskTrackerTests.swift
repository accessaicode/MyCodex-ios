import XCTest
@testable import MyCodex

@MainActor
final class RemoteTaskTrackerTests: XCTestCase {
    private let binding = BindingID(tenantId: "tenant", hostId: "host", deviceId: "device")

    func testQueuedTurnIgnoresIdleHistoryUntilItStartsOrAnswers() {
        let tracker = RemoteTaskTracker { _ in }
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
        XCTAssertEqual(tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a1", generating: false), .ignore,
                       "The previous idle history is still visible while the accepted turn is queued")
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "s"))
        XCTAssertEqual(tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a1", generating: true), .ignore)
        XCTAssertEqual(tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a2", generating: true), .newMessage)
        XCTAssertEqual(tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a2", generating: false), .completed)
        XCTAssertFalse(tracker.hasTasks)
    }

    func testRunningTurnThatEndsWithoutAnswerStopsSilently() {
        let tracker = RemoteTaskTracker { _ in }
        tracker.track(binding: binding, mode: .office, session: "s", latestAssistant: nil)
        XCTAssertEqual(tracker.handleSnapshot(mode: .office, session: "s", latestAssistant: nil, generating: true), .ignore)
        XCTAssertEqual(tracker.handleSnapshot(mode: .office, session: "s", latestAssistant: nil, generating: false), .stop)
        XCTAssertFalse(tracker.hasTasks)
        XCTAssertEqual(tracker.handleSnapshot(mode: .office, session: "s", latestAssistant: "late", generating: false), .ignore)
    }

    func testAnswerInIdleSnapshotCompletesEvenWithoutSeeingItRun() {
        let tracker = RemoteTaskTracker { _ in }
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
        XCTAssertEqual(tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a2", generating: false), .completed)
    }

    func testEventsCompleteStopOrRefreshOnlyTheirOwnModeAndSession() {
        let tracker = RemoteTaskTracker { _ in }
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: nil)
        tracker.track(binding: binding, mode: .office, session: "o", latestAssistant: nil)
        XCTAssertEqual(tracker.observe(event("office.message.completed", session: "s")), .ignore, "Another mode's event")
        XCTAssertEqual(tracker.observe(event("coding.message.delta", session: "s")), .ignore)
        XCTAssertEqual(tracker.observe(event("coding.session.updated", session: "s")), .refresh)
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "s"))
        XCTAssertEqual(tracker.observe(event("coding.message.completed", session: "s")), .completed)
        XCTAssertFalse(tracker.isTracking(mode: .coding, session: "s"))
        XCTAssertEqual(tracker.observe(event("office.message.failed", session: "o")), .stop)
        XCTAssertFalse(tracker.hasTasks)
    }

    func testReplayedFailureDoesNotUntrackNextTurn() {
        let tracker = RemoteTaskTracker { _ in }
        let failure = RemoteEvent(eventType: "coding.message.failed",
                                  payload: .object(["sessionId": .string("s"), "turnId": .string("t1")]))
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: nil)
        XCTAssertEqual(tracker.observe(failure), .stop)
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: nil)
        XCTAssertEqual(tracker.observe(RemoteEvent(eventType: "coding.session.updated",
            payload: .object(["sessionId": .string("s"), "turnId": .string("t2"), "turnStarted": .bool(true)]))), .refresh)
        XCTAssertEqual(tracker.observe(failure), .ignore)
        XCTAssertTrue(tracker.hasTasks)
        XCTAssertEqual(tracker.observe(event("coding.message.completed", session: "s")), .completed)
    }

    func testUserStopUntracksAndAnotherTargetForgetsTasks() {
        let tracker = RemoteTaskTracker { _ in }
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: nil)
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "ignored")
        XCTAssertEqual(tracker.entries.values.first?.latestAssistant, nil, "An existing task keeps its baseline")
        tracker.untrack(binding: binding, mode: .coding, session: "s")
        XCTAssertFalse(tracker.hasTasks)
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: nil)
        let other = BindingID(tenantId: "tenant", hostId: "other", deviceId: "device")
        tracker.track(binding: other, mode: .coding, session: "x", latestAssistant: nil)
        XCTAssertEqual(tracker.entries.keys.map(\.session), ["x"])
        tracker.clear()
        XCTAssertFalse(tracker.hasTasks); XCTAssertNil(tracker.binding)
    }

    func testReconnectRechecksEveryTrackedSessionAndReportsCompletion() async throws {
        var feedback: [RemoteTaskTracker.Feedback] = []
        let tracker = RemoteTaskTracker(interval: .milliseconds(10)) { feedback.append($0) }
        tracker.track(binding: binding, mode: .coding, session: "done", latestAssistant: "a1")
        tracker.track(binding: binding, mode: .coding, session: "failed", latestAssistant: "b1")
        // Both turns started before the connection was lost.
        tracker.handleSnapshot(mode: .coding, session: "done", latestAssistant: "a1", generating: true)
        tracker.handleSnapshot(mode: .coding, session: "failed", latestAssistant: "b1", generating: true)
        let gateway = TrackerGateway(pages: ["done": ("a2", false), "failed": ("b1", false)])
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        try await eventually { !tracker.hasTasks }
        XCTAssertEqual(feedback, [.completed(mode: .coding, turnID: "turn-a2")], "Only the answered task gives completion feedback")
        let reads = await gateway.reads
        XCTAssertEqual(Set(reads), ["done", "failed"])
        tracker.disconnected()
        // The chat may still show a1 when it starts the next send.
        tracker.track(binding: binding, mode: .coding, session: "done", latestAssistant: "a1")
        for type in ["coding.message.completed", "coding.message.failed"] {
            let late = RemoteEvent(eventType: type, payload: .object(["sessionId": .string("done"), "turnId": .string("turn-a2")]))
            XCTAssertEqual(tracker.observe(late), .ignore)
        }
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "done"))
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        defer { tracker.clear() }
        try await eventually { (tracker.entries.values.first?.idleChecks ?? 0) > 0 }
        XCTAssertEqual(feedback.count, 1, "A re-read of the completed answer cannot finish the new task")
    }

    func testPendingReadCannotFinishReplacementTaskInSameSession() async throws {
        for refused in [false, true] {
            var feedback: [RemoteTaskTracker.Feedback] = []
            let tracker = RemoteTaskTracker { feedback.append($0) }
            defer { tracker.clear() }
            let gateway = TrackerGateway(pages: ["s": ("a1", true)])
            await gateway.onNextRead { [binding] in
                tracker.refresh(binding: binding, mode: .coding, session: "s")
                tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1", replacingIdle: true)
                if refused { return RemoteEvent(eventType: "remote.error", errorCode: "session_not_found") }
                return RemoteEvent(eventType: "coding.messages.list.result", payload: .object([
                    "messages": .array([.object(["id": .string("a2"), "role": .string("assistant")])]),
                    "generating": .bool(false)
                ]))
            }
            tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
            tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
            try await eventually { tracker.entries.values.first?.observedRunning == true }
            XCTAssertEqual(tracker.entries.values.first?.latestAssistant, "a1")
            XCTAssertTrue(feedback.isEmpty)
        }
    }

    func testFailureFollowedByNoticesMustBelongToTheCurrentTurnAndFollowTheSend() throws {
        var page = try MessagePage(.object(["messages": .array([
            .object(["id": .string("failed"), "role": .string("system"), "noticeKind": .string("quota"), "turnId": .string("a")]),
            .object(["id": .string("compressed"), "role": .string("system"), "noticeKind": .string("compacted"), "turnId": .string("a")]),
            .object(["id": .string("mode"), "role": .string("system")])
        ]), "generating": .bool(false)]))
        XCTAssertEqual(page.terminalNotice?.id, "failed")
        XCTAssertFalse(page.hasNewTerminalNotice(after: HistoryPosition(afterMessageId: "failed"), queued: false))
        page.messages.append(try ConversationMessage(.object([
            "id": .string("next"), "role": .string("system"), "noticeKind": .string("compacted"), "turnId": .string("b")
        ])))
        XCTAssertNil(page.terminalNotice)
    }

    func testFailureOnReconnectStopsWithoutFeedbackEvenAfterPartialAnswer() async throws {
        var feedback: [RemoteTaskTracker.Feedback] = []
        let tracker = RemoteTaskTracker(interval: .milliseconds(10)) { feedback.append($0) }
        tracker.track(binding: binding, mode: .coding, session: "empty", latestAssistant: "a1",
                      position: HistoryPosition(afterMessageId: "a1"))
        tracker.track(binding: binding, mode: .coding, session: "partial", latestAssistant: "a1")
        tracker.track(binding: binding, mode: .coding, session: "queued", latestAssistant: "a1",
                      position: HistoryPosition(afterMessageId: "a1"), queued: true)
        let earlyFailure = RemoteEvent(eventType: "coding.message.failed",
            payload: .object(["sessionId": .string("replay"), "turnId": .string("turn-a2")]))
        XCTAssertEqual(tracker.observe(earlyFailure), .ignore)
        tracker.track(binding: binding, mode: .coding, session: "replay", latestAssistant: "a1",
                      position: HistoryPosition(afterMessageId: "a1"))
        XCTAssertEqual(tracker.observe(earlyFailure), .ignore)
        let gateway = TrackerGateway(pages: ["empty": ("a1", false), "partial": ("a2", false),
                                             "queued": ("a1", false), "replay": ("a1", false)],
                                     failed: ["empty", "partial", "queued", "replay"])
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        defer { tracker.clear() }
        try await eventually {
            tracker.entries[.init(mode: .coding, session: "replay")]?.idleChecks ?? 0 > 0
        }
        XCTAssertEqual(tracker.entries.count, 2)
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "queued"))
        XCTAssertTrue(feedback.isEmpty)
    }

    func testAwaitingStartIsPolledUntilTheHostReportsRunning() async throws {
        let tracker = RemoteTaskTracker(interval: .milliseconds(10)) { _ in }
        let gateway = TrackerGateway(pages: ["s": ("a1", false)])
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
        try await eventually { await gateway.reads.count >= 3 }
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "s"))
        await gateway.setPage("s", latest: "a1", generating: true)
        try await eventually { tracker.entries.values.first?.observedRunning == true }
        let settled = await gateway.reads.count
        try await Task.sleep(for: .milliseconds(60))
        let later = await gateway.reads.count
        XCTAssertLessThanOrEqual(later - settled, 1, "A running task waits for events or the next connection instead of polling")
        tracker.disconnected()
    }

    func testTaskThatNeverStartsStopsBeingPolledUntilTheNextConnection() async throws {
        let tracker = RemoteTaskTracker(interval: .milliseconds(5), maximumIdleChecks: 3) { _ in }
        let gateway = TrackerGateway(pages: ["s": ("a1", false)])
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
        try await eventually { await gateway.reads.count == 3 }
        try await Task.sleep(for: .milliseconds(60))
        let capped = await gateway.reads.count
        XCTAssertEqual(capped, 3, "An idle queued task is not polled forever")
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "s"), "Live events can still finish it")
        // `session.updated` re-reads it and resets the bound.
        await gateway.emit(event("coding.session.updated", session: "s"))
        try await eventually { await gateway.reads.count == 6 }
        // So does the next connection.
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        try await eventually { await gateway.reads.count == 9 }
        try await Task.sleep(for: .milliseconds(60))
        let again = await gateway.reads.count
        XCTAssertEqual(again, 9)
        tracker.disconnected()
    }

    func testLiveCompletionOfTrackedTaskVibratesWithoutReplayingItsSound() async throws {
        var feedback: [RemoteTaskTracker.Feedback] = []
        let tracker = RemoteTaskTracker(interval: .milliseconds(10)) { feedback.append($0) }
        let gateway = TrackerGateway(pages: ["s": ("a1", true)])
        tracker.track(binding: binding, mode: .coding, session: "s", latestAssistant: "a1")
        tracker.handleSnapshot(mode: .coding, session: "s", latestAssistant: "a1", generating: true)
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        try await eventually {
            await gateway.emit(event("coding.message.completed", session: "s"))
            return !tracker.hasTasks
        }
        XCTAssertEqual(feedback, [.completedLive])
        let suite = "com.mycodex.mobile.tracker-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sounds: [LocalFeedbackCue] = [], haptics = 0
        let preferences = LocalPreferences(defaults: defaults, playSound: { sounds.append($0) }, playHaptic: { haptics += 1 })
        preferences.notifyTrackedTask(.completedLive)
        XCTAssertEqual(haptics, 1); XCTAssertTrue(sounds.isEmpty, "The live event plays its own sound")
        tracker.disconnected()
    }

    func testLiveEventsFromTheConnectionFinishTasksAndHostRefusalDropsThem() async throws {
        let tracker = RemoteTaskTracker(interval: .milliseconds(10)) { _ in }
        let gateway = TrackerGateway(pages: ["live": ("a1", true), "busy": ("c1", false)], refused: ["gone"], busy: ["busy"])
        tracker.track(binding: binding, mode: .coding, session: "busy", latestAssistant: "c1")
        tracker.track(binding: binding, mode: .coding, session: "live", latestAssistant: "a1")
        tracker.track(binding: binding, mode: .coding, session: "gone", latestAssistant: nil)
        tracker.reconnected(binding: binding, gateway: gateway, isCurrent: { true })
        // A deleted session is dropped; any other host error is retried like Android.
        try await eventually { !tracker.isTracking(mode: .coding, session: "gone") && tracker.entries[.init(mode: .coding, session: "live")]?.observedRunning == true }
        try await eventually { await gateway.reads.filter { $0 == "busy" }.count >= 3 }
        XCTAssertTrue(tracker.isTracking(mode: .coding, session: "busy"))
        tracker.untrack(binding: binding, mode: .coding, session: "busy")
        // The tracker subscribes asynchronously; repeat the live event until it is observed.
        try await eventually {
            await gateway.emit(event("coding.message.completed", session: "live"))
            return !tracker.hasTasks
        }
    }

    func testTrackedTaskFeedbackUsesPreferences() throws {
        let suite = "com.mycodex.mobile.tracker-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var sounds: [LocalFeedbackCue] = [], haptics = 0
        let preferences = LocalPreferences(defaults: defaults, playSound: { sounds.append($0) }, playHaptic: { haptics += 1 })
        // Live events play sounds only; Android vibrates only for the tasks it follows.
        preferences.observe(RemoteEvent(eventType: "coding.message.completed", payload: .object(["turnId": .string("untracked")])))
        XCTAssertEqual(sounds, [.turnCompleted]); XCTAssertEqual(haptics, 0)
        sounds.removeAll()
        preferences.notifyTrackedTask(.newMessage)
        XCTAssertEqual(haptics, 1, "Like Android, a new answer always vibrates")
        preferences.notifyTrackedTask(.completed(mode: .coding, turnID: "turn-1"))
        XCTAssertEqual(haptics, 2); XCTAssertEqual(sounds, [.turnCompleted])
        // The live completion for the same turn arriving afterwards is not played twice.
        preferences.observe(RemoteEvent(eventType: "coding.message.completed", payload: .object(["turnId": .string("turn-1")])))
        XCTAssertEqual(sounds, [.turnCompleted])
        preferences.observe(RemoteEvent(eventType: "coding.message.completed", payload: .object(["turnId": .string("turn-2")])))
        XCTAssertEqual(sounds, [.turnCompleted, .turnCompleted])
        // A live event keyed by a request id still matches the turn found in history, both ways.
        preferences.notifyTrackedTask(.completed(mode: .coding, turnID: "turn-3"))
        preferences.observe(RemoteEvent(eventType: "coding.message.completed", payload: .object(["requestId": .string("r3"), "turnId": .string("turn-3")])))
        XCTAssertEqual(sounds.count, 3)
        preferences.observe(RemoteEvent(eventType: "office.message.completed", payload: .object(["requestId": .string("r4"), "turnId": .string("turn-4")])))
        preferences.notifyTrackedTask(.completed(mode: .office, turnID: "turn-4"))
        XCTAssertEqual(sounds.count, 4, "History completion after the live cue does not play again")
    }

    private func event(_ type: String, session: String) -> RemoteEvent {
        RemoteEvent(eventType: type, payload: .object(["sessionId": .string(session)]))
    }
    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<400 {
            if await condition() { return }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Tracker did not reach the expected state", file: file, line: line)
        throw TransportError.timeout
    }
}

private actor TrackerGateway: RemoteGateway {
    private var pages: [String: (latest: String, generating: Bool)]
    private var nextRead: (@MainActor @Sendable () -> RemoteEvent)?
    func onNextRead(_ reply: @escaping @MainActor @Sendable () -> RemoteEvent) { nextRead = reply }
    private let refused: Set<String>
    private let busy: Set<String>
    private let failed: Set<String>
    private var streams: [AsyncStream<RemoteEvent>.Continuation] = []
    private(set) var reads: [String] = []
    init(pages: [String: (String, Bool)], refused: Set<String> = [], busy: Set<String> = [], failed: Set<String> = []) {
        self.failed = failed
        self.pages = pages.mapValues { (latest: $0.0, generating: $0.1) }; self.refused = refused; self.busy = busy
    }
    func setPage(_ session: String, latest: String, generating: Bool) { pages[session] = (latest, generating) }
    func emit(_ event: RemoteEvent) { streams.forEach { $0.yield(event) } }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { streams.append($0) } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        }
        guard command.type.hasSuffix(".messages.list"), let session = command.payload["sessionId"].stringValue else {
            throw TransportError.remote("unsupported_command")
        }
        reads.append(session)
        if let nextRead {
            self.nextRead = nil
            return await nextRead()
        }
        if refused.contains(session) { return RemoteEvent(eventType: "remote.error", errorCode: "session_not_found") }
        if busy.contains(session) { return RemoteEvent(eventType: "remote.error", errorCode: "session_busy") }
        let page = pages[session] ?? (latest: "none", generating: false)
        var messages: [JSONValue] = [.object(["id": .string(page.latest), "role": .string("assistant"),
                                               "turnId": .string("turn-" + page.latest)])]
        if failed.contains(session) {
            messages.append(.object(["id": .string("end"), "role": .string("system"), "noticeKind": .string("quota"),
                                     "turnId": .string("turn-a2"), "content": .string("额度已用完")]))
            messages.append(.object(["id": .string("plan"), "role": .string("system"), "content": .string("已关闭计划模式")]))
        }
        return RemoteEvent(eventType: command.type + ".result", payload: .object([
            "messages": .array(messages),
            "generating": .bool(page.generating), "tailConnected": .bool(true)]))
    }
}
