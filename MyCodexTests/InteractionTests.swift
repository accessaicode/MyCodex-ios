import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class InteractionTests: XCTestCase {
    func testAnswersPreserveSecretWhitespaceAndTrimOptionsLikeAndroid() throws {
        let raw = RemoteEvent(eventType: "tool.input.requested", payload: .object([
            "requestId": .string("opaque"), "questions": .array([
                .object(["id": .string("secret"), "isSecret": .bool(true)]),
                .object(["id": .string("option"), "options": .array([.object(["value": .string(" a "), "label": .string("A")])])])])]))
        let request = try XCTUnwrap(PendingInteraction.parse(raw))
        XCTAssertEqual(request.questions[1].options.first?.value, "a", "Android trims option values when reading them")
        let command = try request.command(answers: ["secret": ["  password  "], "option": [" a "]])
        XCTAssertEqual(command.payload["answers"]["secret"], .array([.string("  password  ")]))
        XCTAssertEqual(command.payload["answers"]["option"], .array([.string("a")]), "and when sending them")
    }
    func testMalformedEntriesAreSkippedWithoutDroppingTheRestLikeAndroid() throws {
        // Options: an empty value falls back to the label (and the other way round); empty ones are skipped.
        let tool = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "tool.input.requested", payload: .object([
            "requestId": .string("t"), "questions": .array([
                .object(["id": .string(" q "), "options": .array([
                    .object(["label": .string(" 标签 ")]), .object(["value": .string("v"), "label": .string("")]),
                    .object(["value": .string(" "), "label": .string(" ")]), .object(["value": .string("v")]), .string("bad")])]),
                .object(["id": .string("")]), .object(["id": .string("q")]), .object(["question": .string("无标识")])])]))))
        XCTAssertEqual(tool.questions.map(\.id), ["q"], "Blank and duplicate questions are skipped, ids trimmed")
        XCTAssertEqual(tool.questions[0].options, [ToolInputOption(value: "标签", label: "标签", detail: nil), ToolInputOption(value: "v", label: "v", detail: nil)])
        XCTAssertThrowsError(try PendingInteraction.parse(RemoteEvent(eventType: "tool.input.requested", payload: .object([
            "requestId": .string("none"), "questions": .array([.object(["id": .string(" ")])])]))), "A question request without questions is skipped as a whole")
        // Decisions: ids are trimmed, case-insensitive and accept Android's aliases; unknown and repeated ones are skipped.
        let approval = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "approval.requested", payload: .object([
            "requestId": .string("a"), "canApproveForSession": .bool(true), "decisions": .array([
                .object(["id": .string(" AllowOnce ")]), .object(["id": .string("ALLOWFORSESSION"), "label": .string(" ")]),
                .object(["id": .string("Allow_Once")]), .object(["id": .string("Decline")]), .object(["id": .string("later")])])]))))
        XCTAssertEqual(approval.choices.map(\.id), ["allow_once", "allow_for_session", "decline"])
        XCTAssertEqual(approval.choices.map(\.label), ["允许一次", "允许本会话", "拒绝"])
        XCTAssertEqual(try approval.command(choice: "allow_for_session").payload["decision"], .string("allow_for_session"))
        let plan = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "plan.execution.requested", payload: .object([
            "requestId": .string("p"), "actions": .array([.object(["id": .string(" EXECUTE ")]), .object(["id": .string("Continue")])])]))))
        XCTAssertEqual(plan.choices.map(\.id), ["execute", "continue"])
        // A snapshot with one unreadable entry keeps every other pending request.
        var index = PendingInteractionIndex()
        let good = try InteractionFixtures.request("good")
        XCTAssertFalse(try index.observe(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string(" ")]))))
        XCTAssertTrue(index.requiresSnapshot, "Still waiting for the first snapshot")
        try index.apply([good], snapshot: index.beginSnapshot())
        XCTAssertFalse(try index.observe(RemoteEvent(eventType: "tool.input.requested", payload: .object(["requestId": .string("broken")]))))
        XCTAssertFalse(index.requiresSnapshot, "A bad entry does not invalidate the known requests")
        XCTAssertEqual(index.values.map(\.id.requestID), ["good"])
    }
    func testSnapshotSkipsUnreadableEntryAndKeepsTheOthers() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("kept"),
                                   RemoteEvent(eventType: "tool.input.requested", payload: .object(["requestId": .string("broken"), "questions": .array([])])),
                                   InteractionFixtures.event("kept"), InteractionFixtures.event("also", kind: .plan)])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        XCTAssertTrue(store.ready)
        XCTAssertEqual(store.requests.map(\.id.requestID), ["kept", "also"])
        XCTAssertNil(store.errorText)
        // A live request this phone cannot read is skipped; the others stay answerable.
        await gateway.emit(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("")])))
        await gateway.emit(InteractionFixtures.event("late"))
        await eventually { store.requests.count == 3 }
        XCTAssertTrue(store.ready); XCTAssertNil(store.errorText)
        XCTAssertTrue(store.canRespond(InteractionKey(kind: .approval, requestID: "kept")))
        store.invalidate()
    }
    func testTypedAnswersSurviveReconnectForRequestsStillPending() async throws {
        let first = InteractionGateway(), second = InteractionGateway()
        await first.setSnapshot([InteractionFixtures.event("q", kind: .tool), InteractionFixtures.event("done", kind: .tool)])
        await second.setSnapshot([InteractionFixtures.event("q", kind: .tool)])
        let coordinator = PendingInteractionCoordinator(announce: { _ in })
        let binding = TestBindings.make(hostName: "合成电脑")
        _ = try await coordinator.activate(binding: binding, gateway: first, isCurrent: { true })
        let store = try XCTUnwrap(coordinator.store)
        let pending = InteractionKey(kind: .tool, requestID: "q"), finished = InteractionKey(kind: .tool, requestID: "done")
        store.saveAnswerDraft(pending, question: "free", draft: ToolAnswerDraft(text: "已输入"))
        store.saveAnswerDraft(finished, question: "free", draft: ToolAnswerDraft(text: "会丢弃"))
        coordinator.invalidate()
        XCTAssertTrue(store.answerDraft(pending).isEmpty == false, "A disconnect keeps typed answers")
        _ = try await coordinator.activate(binding: binding, gateway: second, isCurrent: { true })
        let next = try XCTUnwrap(coordinator.store)
        XCTAssertFalse(next === store)
        XCTAssertEqual(next.answerDraft(pending)["free"]?.text, "已输入", "Re-applied after the new snapshot (Android `retainPending`)")
        XCTAssertTrue(next.answerDraft(finished).isEmpty, "A request the target no longer lists loses its answers")
        // Another target starts without them.
        _ = try await coordinator.activate(binding: TestBindings.make(hostName: "合成电脑"), gateway: second, isCurrent: { true })
        XCTAssertTrue(try XCTUnwrap(coordinator.store).answerDraft(pending).isEmpty)
        coordinator.invalidate()
    }
    func testUnknownInteractionRemainsVisibleAndCannotBeAnswered() throws {
        let event = RemoteEvent(eventType: "future.requested", payload: .object(["requestId": .string("future"), "questionText": .string("新类型问题")]))
        let request = try XCTUnwrap(PendingInteraction.parse(event))
        XCTAssertEqual(request.id.kind, .unsupported)
        XCTAssertThrowsError(try request.command(choice: "allow_once"))
        XCTAssertThrowsError(try request.cancelCommand())
        var index = PendingInteractionIndex()
        try index.apply([request], snapshot: index.beginSnapshot())
        XCTAssertEqual(index.values.count, 1)
        try index.observe(RemoteEvent(eventType: "future.completed", payload: .object(["requestId": .string("future")])))
        XCTAssertTrue(index.values.isEmpty)
    }
    func testUnknownInteractionNamespacesWithSameRequestIDRemainIndependent() throws {
        func event(_ type: String) -> RemoteEvent { RemoteEvent(eventType: type, payload: .object(["requestId": .string("same")])) }
        var index = PendingInteractionIndex()
        let requests = try ["future.x.requested", "future.y.requested"].map { try XCTUnwrap(PendingInteraction.parse(event($0))) }
        try index.apply(requests, snapshot: index.beginSnapshot())
        XCTAssertEqual(index.values.count, 2)
        try index.observe(event("future.x.completed"))
        XCTAssertEqual(index.values.map(\.eventType), ["future.y.requested"])
    }
    func testUnknownCompletionBeforeSnapshotPreventsResurrection() throws {
        var index = PendingInteractionIndex()
        let snapshot = index.beginSnapshot()
        let payload: JSONValue = .object(["requestId": .string("future")])
        try index.observe(RemoteEvent(eventType: "future.x.completed", payload: payload))
        let requested = RemoteEvent(eventType: "future.x.requested", payload: payload)
        try index.apply([XCTUnwrap(PendingInteraction.parse(requested))], snapshot: snapshot)
        XCTAssertTrue(index.values.isEmpty)
        try index.observe(requested)
        XCTAssertTrue(index.values.isEmpty)
    }
    func testUnrelatedTokenEventsNeverChangeInteractionIndex() throws {
        var index = PendingInteractionIndex()
        try index.apply([InteractionFixtures.request("pending")], snapshot: index.beginSnapshot())
        let before = index.beginSnapshot()
        for _ in 0..<1000 {
            let event = RemoteEvent(eventType: "coding.message.delta", payload: .object(["text": .string("token")]))
            XCTAssertFalse(index.acceptsEvent(event)); try index.observe(event)
        }
        XCTAssertEqual(index.beginSnapshot().revision, before.revision)
        XCTAssertEqual(index.values.map(\.id.requestID), ["pending"])
    }
    func testCompletionDuringSnapshotCannotResurrectRequest() throws {
        var index = PendingInteractionIndex()
        let token = index.beginSnapshot()
        try index.observe(InteractionFixtures.completed("first"))
        try index.apply([InteractionFixtures.request("first")], snapshot: token)
        XCTAssertTrue(index.values.isEmpty)
        try index.observe(InteractionFixtures.event("first"))
        XCTAssertTrue(index.values.isEmpty)
    }
    func testNewRequestDuringSnapshotIsPreservedWhenAbsentFromOlderSnapshot() throws {
        var index = PendingInteractionIndex()
        let token = index.beginSnapshot()
        try index.observe(InteractionFixtures.event("new"))
        try index.apply([], snapshot: token)
        XCTAssertEqual(index.values.map(\.id.requestID), ["new"])
        try index.apply([], snapshot: index.beginSnapshot())
        XCTAssertTrue(index.values.isEmpty)
    }
    func testSameRequestAcrossInteractionKindsDoesNotCollide() throws {
        var index = PendingInteractionIndex()
        let approval = try InteractionFixtures.request("same")
        let plan = try InteractionFixtures.request("same", kind: .plan)
        try index.apply([approval, plan], snapshot: index.beginSnapshot())
        try index.observe(InteractionFixtures.completed("same"))
        XCTAssertEqual(index.values.map(\.id.kind), [.plan])
    }
    func testTombstonesAreBoundedAndOldSnapshotsRejected() throws {
        var index = PendingInteractionIndex()
        let old = index.beginSnapshot()
        for n in 0..<600 { try index.observe(InteractionFixtures.completed("done-\(n)")) }
        XCTAssertFalse(try index.observe(InteractionFixtures.completed(String(repeating: "x", count: 1025))), "An unreadable completion is skipped")
        XCTAssertEqual(index.tombstoneCount, 512)
        XCTAssertTrue(index.requiresSnapshot)
        XCTAssertThrowsError(try index.apply([InteractionFixtures.request("done-0")], snapshot: old))
        try index.observe(InteractionFixtures.event("done-0"))
        XCTAssertTrue(index.values.isEmpty)
        try index.apply([], snapshot: index.beginSnapshot())
        XCTAssertFalse(index.requiresSnapshot)
    }
    func testEvictionWhileApplyingSnapshotDoesNotResurrectCompletedRequest() throws {
        var index = PendingInteractionIndex()
        try index.apply([InteractionFixtures.request("pending")], snapshot: index.beginSnapshot())
        for n in 0..<512 { try index.observe(InteractionFixtures.completed("done-\(n)")) }
        let token = index.beginSnapshot()
        try index.apply([InteractionFixtures.request("done-0")], snapshot: token)
        XCTAssertTrue(index.values.isEmpty)
    }
    func testSnapshotUpdatesCannotReplaceNewerEventDetails() throws {
        var index = PendingInteractionIndex()
        try index.apply([InteractionFixtures.request("request")], snapshot: index.beginSnapshot())
        let token = index.beginSnapshot()
        var event = InteractionFixtures.event("request")
        var payload = try XCTUnwrap(event.payload.objectValue); payload["questionText"] = .string("新问题")
        event = RemoteEvent(eventType: event.eventType, payload: .object(payload))
        try index.observe(event)
        try index.apply([InteractionFixtures.request("request")], snapshot: token)
        XCTAssertEqual(index.values.first?.question, "新问题")
    }
    func testAbsentAssociationAndUnadvertisedChoicesAreNeverInvented() throws {
        let value = try InteractionFixtures.request("approval")
        XCTAssertNil(value.sessionID, "No session is invented"); XCTAssertNil(value.threadID)
        XCTAssertThrowsError(try value.command(choice: "allow_for_session"))
        // Android supplies defaults only when the host omitted the list; an empty list offers nothing.
        let missingChoices = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("missing")]))))
        XCTAssertEqual(missingChoices.choices.map(\.id), ["allow_once", "decline"])
        XCTAssertEqual(missingChoices.choices.map(\.label), ["允许一次", "拒绝"])
        XCTAssertNoThrow(try missingChoices.command(choice: "allow_once"))
        XCTAssertThrowsError(try missingChoices.command(choice: "allow_for_session"))
        let emptyChoices = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("empty"), "decisions": .array([])]))))
        XCTAssertTrue(emptyChoices.choices.isEmpty)
        XCTAssertThrowsError(try emptyChoices.command(choice: "allow_once"))
        let missingPlan = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "plan.execution.requested", payload: .object(["requestId": .string("plan")]))))
        XCTAssertEqual(missingPlan.choices.map(\.label), ["执行计划", "继续讨论"])
        XCTAssertEqual(missingPlan.title, "计划已生成"); XCTAssertEqual(missingPlan.question, "是否执行计划？")
        let unknownOnly = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "plan.execution.requested", payload: .object(["requestId": .string("future"), "actions": .array([.object(["id": .string("future")])])]))))
        XCTAssertTrue(unknownOnly.choices.isEmpty, "A present list with only unknown actions is not replaced by defaults")
        var event = InteractionFixtures.event("approval")
        var payload = try XCTUnwrap(event.payload.objectValue)
        payload["decisions"] = .array([.object(["id": .string("allow_once"), "enabled": .bool(false)])])
        event = RemoteEvent(eventType: event.eventType, payload: .object(payload))
        XCTAssertThrowsError(try XCTUnwrap(PendingInteraction.parse(event)).command(choice: "allow_once"))
    }
    func testPlanUsesThreadAndToolAnswerValidation() throws {
        let plan = try InteractionFixtures.request("plan", kind: .plan)
        let command = try plan.command(choice: "execute")
        XCTAssertEqual(command.type, "plan.execution.respond")
        XCTAssertEqual(command.payload["threadId"], .string("thread-synthetic"))
        let tool = try InteractionFixtures.request("tool", kind: .tool)
        XCTAssertEqual(try tool.command(answers: ["choice": ["a"], "free": ["输入"]]).payload["answers"]["choice"], .array([.string("a")]))
        XCTAssertThrowsError(try tool.command(answers: ["choice": ["unknown"], "free": ["输入"]]))
        XCTAssertThrowsError(try tool.command(answers: ["choice": ["a", "b"], "free": ["输入"]]))
        // Android sends secret answers exactly as typed and only rejects an empty one.
        XCTAssertEqual(try tool.command(answers: ["choice": ["a"], "free": [" "]]).payload["answers"]["free"], .array([.string(" ")]))
        XCTAssertThrowsError(try tool.command(answers: ["choice": ["a"], "free": [""]]))
        XCTAssertThrowsError(try tool.command(answers: ["choice": ["a"]]))
        XCTAssertEqual(try tool.cancelCommand().type, "tool.input.cancel")
    }
    func testDuplicateClickSendsExactlyOneAndCompletionIsAuthoritative() async throws {
        let gateway = InteractionGateway()
        let request = try InteractionFixtures.request("a")
        await gateway.setSnapshot([InteractionFixtures.event("a")])
        let store = InteractionStore(gateway: gateway, hostName: "测试电脑", isCurrent: { true })
        await store.start()
        await gateway.holdResponses(true)
        let first = Task { await store.respond(request.id, choice: "allow_once") }
        await gateway.waitForResponseRequest()
        await store.respond(request.id, choice: "allow_once")
        let count = await gateway.responseCount
        XCTAssertEqual(count, 1)
        await gateway.finishResponse(.success(RemoteEvent(eventType: "approval.response.result", payload: .object(["requestId": .string("a"), "completed": .bool(true)]))))
        await first.value
        XCTAssertTrue(store.requests.isEmpty)
        XCTAssertNil(store.responseState(request.id))
    }
    func testTimeoutNeverReplaysAndRefreshPreservesQuestion() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("a")])
        let store = InteractionStore(gateway: gateway, hostName: "测试电脑", isCurrent: { true })
        await store.start()
        await gateway.failResponses(.timeout)
        let key = InteractionKey(kind: .approval, requestID: "a")
        await store.respond(key, choice: "allow_once")
        XCTAssertEqual(store.responseState(key), .uncertain)
        XCTAssertFalse(store.canRespond(key))
        await store.respond(key, choice: "allow_once")
        let before = await gateway.responseCount
        XCTAssertEqual(before, 1)
        await store.refresh()
        let after = await gateway.responseCount
        XCTAssertEqual(after, before)
        XCTAssertTrue(store.canRespond(key))
        XCTAssertEqual(store.requests.first?.question, "是否允许合成操作？")
    }
    func testSnapshotStartedBeforeFailureDoesNotClearNewUncertainty() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("a")])
        let store = InteractionStore(gateway: gateway, hostName: "测试电脑", isCurrent: { true })
        await store.start()
        await gateway.holdResponses(true); await gateway.holdSnapshots(true)
        let key = InteractionKey(kind: .approval, requestID: "a")
        let send = Task { await store.respond(key, choice: "allow_once") }
        await gateway.waitForResponseRequest()
        let refresh = Task { await store.refresh() }
        await gateway.waitForSnapshotRequest()
        await gateway.finishResponse(.failure(TransportError.timeout)); await send.value
        await gateway.finishSnapshot(); await refresh.value
        XCTAssertEqual(store.responseState(key), .uncertain)
        XCTAssertFalse(store.canRespond(key))
    }
    func testOldTargetSnapshotCannotUpdateStore() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("old")]); await gateway.holdSnapshots(true)
        let scope = InteractionTestScope()
        let store = InteractionStore(gateway: gateway, hostName: "旧电脑", isCurrent: { scope.current })
        let refresh = Task { await store.refresh() }
        await gateway.waitForSnapshotRequest()
        scope.current = false; store.invalidate()
        await gateway.finishSnapshot(); await refresh.value
        XCTAssertTrue(store.requests.isEmpty); XCTAssertFalse(store.ready)
    }

    func testLegacyHostCanAnswerLiveRequestsWithoutPretendingSnapshotRecovery() async throws {
        let gateway = InteractionGateway()
        await gateway.failSnapshots(.remote("unsupported_command"))
        let store = InteractionStore(gateway: gateway, hostName: "旧版合成电脑", isCurrent: { true })
        await store.start()
        XCTAssertTrue(store.liveOnly); XCTAssertTrue(store.ready); XCTAssertNil(store.snapshotPayload)
        await gateway.emit(InteractionFixtures.event("live"))
        await eventually { store.requests.count == 1 }
        let key = InteractionKey(kind: .approval, requestID: "live")
        XCTAssertTrue(store.canRespond(key))
        await gateway.failResponses(.timeout)
        await store.respond(key, choice: "allow_once")
        XCTAssertEqual(store.responseState(key), .uncertain)
        await store.refresh()
        XCTAssertFalse(store.canRespond(key), "An unsupported snapshot cannot resolve an uncertain write")
        await gateway.finishEvents()
        await eventually { !store.ready }
        XCTAssertTrue(store.requests.isEmpty)
        await store.start()
        XCTAssertTrue(store.ready); XCTAssertTrue(store.requests.isEmpty)
        store.invalidate()
    }

    func testLegacyFallbackNeverTreatsNetworkOrMalformedEventsAsVerified() async throws {
        let gateway = InteractionGateway()
        await gateway.failSnapshots(.network)
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        XCTAssertFalse(store.ready); XCTAssertFalse(store.liveOnly)
        await gateway.failSnapshots(.remote("unsupported_command"))
        // A skipped unreadable request means the live events are no longer a complete baseline.
        await gateway.emit(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("")])))
        await gateway.emit(InteractionFixtures.event("seen"))
        await eventually { store.requests.contains { $0.id.requestID == "seen" } }
        await store.refresh()
        XCTAssertFalse(store.ready); XCTAssertFalse(store.liveOnly)
        store.invalidate()
    }

    func testClosedStreamCannotAcceptLateResponseIntoReplacementStream() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("same")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start(); await gateway.holdResponses(true)
        let key = InteractionKey(kind: .approval, requestID: "same")
        let send = Task { await store.respond(key, choice: "allow_once") }
        await gateway.waitForResponseRequest()
        await gateway.finishEvents(); await eventually { !store.ready }
        await store.start()
        XCTAssertTrue(store.canRespond(key))
        await gateway.finishResponse(.success(RemoteEvent(eventType: "approval.response.result", payload: .object(["requestId": .string("same"), "completed": .bool(true)]))))
        await send.value
        XCTAssertTrue(store.canRespond(key)); XCTAssertEqual(store.requests.count, 1)
        store.invalidate()
    }

    func testQueuedActionCannotApproveUpdatedRequestThatUserHasNotSeen() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("same")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        let original = try XCTUnwrap(store.requests.first)
        var payload = try XCTUnwrap(InteractionFixtures.event("same").payload.objectValue)
        payload["questionText"] = .string("已更改的操作，不是用户原先阅读的内容")
        await gateway.emit(RemoteEvent(eventType: "approval.requested", payload: .object(payload)))
        await eventually { store.requests.first != original }
        await store.respond(original.id, choice: "allow_once", expected: original)
        let sent = await gateway.responseCount
        XCTAssertEqual(sent, 0)
        XCTAssertTrue(store.canRespond(original.id))
        store.invalidate()
    }

    func testRequestIDUsesNonBlankPayloadValueOtherwiseEnvelope() throws {
        let blank = RemoteEvent(requestId: "envelope", eventType: "approval.requested", payload: .object(["requestId": .string("  ")]))
        XCTAssertEqual(try PendingInteraction.parse(blank)?.id.requestID, "envelope")
        let payload = RemoteEvent(requestId: "envelope", eventType: "approval.requested", payload: .object(["requestId": .string("payload")]))
        XCTAssertEqual(try PendingInteraction.parse(payload)?.id.requestID, "payload")
        XCTAssertThrowsError(try PendingInteraction.parse(RemoteEvent(requestId: " ", eventType: "approval.requested", payload: .object(["requestId": .string("")]))))
        var index = PendingInteractionIndex()
        try index.apply([XCTUnwrap(PendingInteraction.parse(payload))], snapshot: index.beginSnapshot())
        try index.observe(RemoteEvent(requestId: "payload", eventType: "approval.completed", payload: .object(["requestId": .string("")])))
        XCTAssertTrue(index.values.isEmpty, "A blank completion id falls back to the envelope")
    }
    func testToolTitleQuestionAndCancelLabelFallbacksMatchAndroid() throws {
        func tool(_ extra: [String: JSONValue]) throws -> PendingInteraction {
            var payload: [String: JSONValue] = ["requestId": .string("t"), "questions": .array([.object(["id": .string("q")])])]
            payload.merge(extra) { $1 }
            return try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "tool.input.requested", payload: .object(payload))))
        }
        let plan = try tool(["title": .string(" ")])
        XCTAssertEqual(plan.title, "计划模式"); XCTAssertEqual(plan.cancelLabel, "取消")
        let async = try tool(["kind": .string("async")])
        XCTAssertEqual(async.title, "待回答问题"); XCTAssertEqual(async.cancelLabel, "忽略")
        XCTAssertEqual(try tool(["title": .string("主机标题")]).title, "主机标题")
        let approval = try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("a"), "summaryText": .string("摘要")]))))
        XCTAssertEqual(approval.title, "审批请求"); XCTAssertEqual(approval.question, "摘要")
    }
    func testFreeTextAndOptionAnswersAreTrimmedUnlessSecret() throws {
        let raw = RemoteEvent(eventType: "tool.input.requested", payload: .object(["requestId": .string("n"), "questions": .array([
            .object(["id": .string("plain")]),
            .object(["id": .string("other"), "isOther": .bool(true), "options": .array([.object(["value": .string(" a ")])])]),
            .object(["id": .string("closed"), "options": .array([.object(["value": .string("b")])])])])]))
        let request = try XCTUnwrap(PendingInteraction.parse(raw))
        let command = try request.command(answers: ["plain": ["  答案  "], "other": ["  自定义  "], "closed": ["b"]])
        XCTAssertEqual(command.payload["answers"]["plain"], .array([.string("答案")]))
        XCTAssertEqual(command.payload["answers"]["other"], .array([.string("自定义")]))
        XCTAssertEqual(try request.command(answers: ["plain": ["x"], "other": [" a "], "closed": ["b"]]).payload["answers"]["other"], .array([.string("a")]))
        XCTAssertThrowsError(try request.command(answers: ["plain": ["   "], "other": [" a "], "closed": ["b"]]))
        XCTAssertThrowsError(try request.command(answers: ["plain": ["x"], "other": [" a "], "closed": ["自定义"]]), "Free text needs isOther")
    }
    func testTurnEndRechecksPendingRequestsAndHidesThemUntilConfirmed() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("kept"), InteractionFixtures.event("finished")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        XCTAssertEqual(store.requests.count, 2)
        // The turn ended without a completion event reaching the phone.
        await gateway.setSnapshot([InteractionFixtures.event("kept")]); await gateway.holdSnapshots(true)
        await gateway.emit(RemoteEvent(eventType: "office.message.completed", payload: .object(["sessionId": .string("s")])))
        await gateway.waitForSnapshotRequest()
        XCTAssertTrue(store.awaitingRecheck); XCTAssertFalse(store.ready); XCTAssertTrue(store.requests.isEmpty)
        await gateway.finishSnapshot()
        await eventually { store.ready }
        XCTAssertEqual(store.requests.map(\.id.requestID), ["kept"])
        await gateway.holdSnapshots(false); await gateway.failSnapshots(.network)
        await gateway.emit(RemoteEvent(eventType: "coding.message.failed", payload: .object(["sessionId": .string("s")])))
        await eventually { store.errorText == InteractionStore.recheckFailureText }
        XCTAssertFalse(store.ready); XCTAssertTrue(store.requests.isEmpty)
        store.invalidate()
    }
    func testTurnEndWithoutKnownRequestsDoesNotReadSnapshot() async throws {
        let gateway = InteractionGateway()
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        await gateway.failSnapshots(.network)
        await gateway.emit(RemoteEvent(eventType: "coding.message.completed", payload: .object(["sessionId": .string("s")])))
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(store.ready); XCTAssertFalse(store.awaitingRecheck)
        store.invalidate()
    }
    func testTypedToolAnswersSurviveReopeningUntilRequestCompletes() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("tool", kind: .tool)])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        let key = try XCTUnwrap(store.requests.first?.id)
        store.saveAnswerDraft(key, question: "free", draft: ToolAnswerDraft(text: "稍后继续输入"))
        store.saveAnswerDraft(key, question: "choice", draft: ToolAnswerDraft(option: "b"))
        XCTAssertEqual(store.answerDraft(key)["free"]?.text, "稍后继续输入")
        XCTAssertEqual(store.answerDraft(key)["choice"]?.option, "b")
        await gateway.emit(InteractionFixtures.completed("tool", kind: .tool))
        await eventually { store.requests.isEmpty }
        XCTAssertTrue(store.answerDraft(key).isEmpty)
        store.saveAnswerDraft(key, question: "free", draft: ToolAnswerDraft(text: "已完成的请求不再保存"))
        XCTAssertTrue(store.answerDraft(key).isEmpty)
        store.invalidate()
    }
    func testExplicitHostRefusalShowsFriendlyTextAndAllowsCorrection() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([InteractionFixtures.event("a")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        let key = InteractionKey(kind: .approval, requestID: "a")
        await gateway.failResponses(.remote("operation_id_required"))
        await store.respond(key, choice: "allow_once")
        XCTAssertNil(store.responseState(key)); XCTAssertTrue(store.canRespond(key))
        XCTAssertEqual(store.errorText, "提交失败：请更新手机端 MyCodex，再尝试操作。")
        await gateway.failResponses(.remote("host_busy"))
        await store.respond(key, choice: "allow_once")
        XCTAssertNil(store.responseState(key)); XCTAssertEqual(store.errorText, "提交失败：host_busy")
        await gateway.failResponses(.remote("operation_outcome_unknown"))
        await store.respond(key, choice: "allow_once")
        XCTAssertEqual(store.responseState(key), .uncertain, "The host may already have executed it")
        XCTAssertEqual(store.errorText, "提交失败：电脑可能已经执行。请先刷新会话或待审批列表，确认结果。")
        store.invalidate()
    }
    func testAmbiguousOrRepeatRefusalCodesStayUncertainUntilRefresh() async throws {
        for code in ["operation_conflict", "operation_expired", "request_timeout"] {
            let gateway = InteractionGateway()
            await gateway.setSnapshot([InteractionFixtures.event("a")])
            let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
            await store.start()
            let key = InteractionKey(kind: .approval, requestID: "a")
            await gateway.failResponses(.remote(code))
            await store.respond(key, choice: "allow_once")
            XCTAssertEqual(store.responseState(key), .uncertain, code)
            XCTAssertFalse(store.canRespond(key), code)
            store.invalidate()
        }
    }

    // MARK: Request page

    /// Over the chat the page is Android's dialog: the question, a distinct summary and the
    /// details under "详细信息" in a box sized to them; no raw session ID or "核对状态". Unlike
    /// Android it always names the target first, so an approval says where it runs. Pushed from the
    /// pending list it also offers "核对状态".
    func testRequestOverChatShowsTheDialogContentWithDetailsSizedToTheirText() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([Self.detailedApproval("dialog", details: "合成命令\n合成目录")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let request = try XCTUnwrap(store.requests.first)

        let detail = InteractionDetailViewController(request: request, store: store)
        let window = Self.window(UINavigationController(rootViewController: detail))
        defer { window.isHidden = true; window.rootViewController = nil }
        let texts = Self.texts(in: detail.view)
        XCTAssertEqual(Array(texts.prefix(5)), ["目标：合成电脑", "是否允许运行合成检查？", "合成命令摘要", "详细信息", "合成命令\n合成目录"])
        XCTAssertFalse(texts.contains { $0.contains("session-raw-id") })
        XCTAssertNil(Self.button("核对状态", in: detail.view))
        for id in ["interaction-choice-allow_once", "interaction-later", "interaction-choice-decline"] {
            XCTAssertNotNil(Self.views(in: detail.view).first { $0.accessibilityIdentifier == id }, id)
        }
        let heading = try XCTUnwrap(Self.views(in: detail.view).compactMap { $0 as? UILabel }.first { $0.text == "详细信息" })
        XCTAssertTrue(heading.accessibilityTraits.contains(.header))
        let details = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-details" } as? UITextView)
        XCTAssertTrue(details.isSelectable); XCTAssertFalse(details.isEditable)
        let needed = details.sizeThatFits(CGSize(width: details.bounds.width, height: .greatestFiniteMagnitude)).height
        XCTAssertEqual(details.frame.height, max(44, needed.rounded(.up)), accuracy: 1, "Short details are sized to their text")

        let list = UINavigationController(rootViewController: UIViewController())
        let pushed = InteractionDetailViewController(request: request, store: store)
        list.pushViewController(pushed, animated: false)
        pushed.loadViewIfNeeded()
        XCTAssertEqual(Array(Self.texts(in: pushed.view).prefix(2)), ["目标：合成电脑", "是否允许运行合成检查？"])
        XCTAssertFalse(Self.texts(in: pushed.view).contains { $0.contains("session-raw-id") }, "Session IDs are never shown")

        // With its connection the page names the target as the rest of the app does.
        let named = InteractionDetailViewController(request: request, store: store)
        named.context = RemoteContext(binding: TestBindings.make(hostName: "合成电脑 · Windows"), gateway: gateway, generation: 0, interactionStore: store)
        _ = UINavigationController(rootViewController: named)
        named.loadViewIfNeeded()
        XCTAssertEqual(Self.texts(in: named.view).first, "目标：合成电脑 · Windows")
        XCTAssertNotNil(Self.button("核对状态", in: pushed.view))
    }

    /// Windows starts the details with the summary: whole lines of it are not repeated above them.
    /// A summary that is only part of a longer line says something of its own and stays.
    func testSummaryIsHiddenOnlyWhenTheDetailsOrQuestionShowItInFull() throws {
        func summary(_ summary: String, question: String = "是否允许？", details: String?) throws -> String? {
            var payload: [String: JSONValue] = ["requestId": .string("a"), "questionText": .string(question), "summaryText": .string(summary)]
            payload["detailsText"] = details.map(JSONValue.string)
            return try XCTUnwrap(PendingInteraction.parse(RemoteEvent(eventType: "approval.requested", payload: .object(payload)))).distinctSummary
        }
        XCTAssertNil(try summary("审批请求：运行命令。", details: "审批请求：运行命令。\r\n\r\n完整命令：swift test"), "Windows line endings")
        XCTAssertNil(try summary("第一行\n第二行", details: "前文\r\n第一行\r\n第二行"))
        XCTAssertNil(try summary("第一行\n第二行", details: "工作目录：D:\\Work\n第一行\n第二行 \n完整命令：x"))
        XCTAssertNil(try summary(" 是否允许？ ", details: nil), "The question says it already")
        XCTAssertEqual(try summary("swift test", details: "完整命令：swift test --filter A"), "swift test")
        XCTAssertEqual(try summary("第一行\n第二行", details: "第一行\n其他\n第二行"), "第一行\n第二行", "The lines must follow each other")
        XCTAssertEqual(try summary("合成摘要", details: nil), "合成摘要")
    }

    /// 允许一次 is the page's main action and 稍后处理 the quietest; the order stays as VoiceOver
    /// reads it, and an up-to-date request shows no status line.
    func testAnswersAreRankedWithoutChangingTheirOrder() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([RemoteEvent(eventType: "approval.requested", payload: .object([
            "requestId": .string("ranked"), "questionText": .string("是否允许？"), "detailsText": .string("合成命令"), "canApproveForSession": .bool(true),
            "decisions": .array(["allow_once", "allow_for_session", "decline"].map { .object(["id": .string($0)]) })]))])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let detail = InteractionDetailViewController(request: try XCTUnwrap(store.requests.first), store: store)
        let window = Self.window(UINavigationController(rootViewController: detail))
        defer { window.isHidden = true; window.rootViewController = nil }
        let answers = Self.views(in: detail.view).compactMap { $0 as? UIButton }.filter { $0.accessibilityIdentifier?.hasPrefix("interaction-") == true }
        XCTAssertEqual(answers.map(\.accessibilityIdentifier), ["interaction-choice-allow_once", "interaction-choice-allow_for_session",
                                                                "interaction-later", "interaction-choice-decline"])
        XCTAssertEqual(answers[0].configuration?.baseBackgroundColor, AppColors.accent)
        XCTAssertEqual(answers.filter { $0.configuration?.baseBackgroundColor == AppColors.accent }.count, 1, "One main action")
        XCTAssertEqual(answers[3].configuration?.baseForegroundColor, AppColors.error)
        XCTAssertEqual(answers[3].configuration?.background.strokeColor, AppColors.error, "It has no fill, so the edge shows it is a button")
        XCTAssertGreaterThanOrEqual(answers[3].configuration?.background.strokeWidth ?? 0, 1)
        // Shown, and read by VoiceOver, one below the other in that order, also where titles wrap.
        detail.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        for _ in 0..<3 { window.layoutIfNeeded(); await Task.yield() }
        let frames = answers.map { $0.convert($0.bounds, to: detail.view) }
        for (above, below) in zip(frames, frames.dropFirst()) { XCTAssertGreaterThanOrEqual(below.minY - above.maxY, 8) }
        let status = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-status" })
        XCTAssertTrue(status.isHidden, "Nothing to report")
        let details = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-details" } as? UITextView)
        XCTAssertEqual(details.font?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace), true)

        await gateway.failResponses(.remote("host_busy"))
        answers[0].sendActions(for: .primaryActionTriggered)
        // Submitting is reported first.
        await eventually { !status.isHidden && (status as? UILabel)?.text?.contains("提交失败") == true }
    }

    /// Like Android's pending reminder rows: the request title and the target. A conversation this
    /// phone opened recently adds its title; a session ID is never shown.
    func testPendingListRowsShowTitleTargetAndKnownConversation() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([Self.detailedApproval("known", details: "合成命令", session: "session-known"),
                                   Self.detailedApproval("unknown", details: "合成命令", session: "session-unknown")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let binding = TestBindings.make(hostName: "合成电脑 · Windows")
        let suite = "com.mycodex.mobile.tests.rows." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentSessionStore(defaults: defaults)
        recents.record(RecentSession(target: binding.hostId, targetName: binding.displayName, mode: RemoteMode.coding.rawValue,
                                     workspace: "w", workspaceName: "合成项目", session: "session-known", title: "合成会话"),
                       account: binding.id.tenantId)
        let list = InteractionsViewController(context: RemoteContext(binding: binding, gateway: gateway, generation: 0, interactionStore: store))
        list.recents = recents
        list.loadViewIfNeeded()
        let table = try XCTUnwrap(list.tableView)
        await eventually { table.numberOfSections == 1 && table.numberOfRows(inSection: 0) == 2 }
        let rows = try (0..<2).map { row -> UIListContentConfiguration in
            let cell = try XCTUnwrap(table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: row, section: 0)))
            return try XCTUnwrap(cell.contentConfiguration as? UIListContentConfiguration)
        }
        XCTAssertEqual(rows.map(\.text), ["审批请求", "审批请求"])
        XCTAssertEqual(rows.map(\.secondaryText), [binding.displayName + " · 合成会话", binding.displayName])
        XCTAssertNil(table.dataSource?.tableView?(table, titleForHeaderInSection: 0), "The rows name the target themselves")
    }

    func testPendingRowDetailAndRecentConversationTitle() throws {
        XCTAssertEqual(PendingRequestRow.detail(targetName: "电脑 · 目标", sessionTitle: "会话"), "电脑 · 目标 · 会话")
        XCTAssertEqual(PendingRequestRow.detail(targetName: "电脑 · 目标", sessionTitle: " "), "电脑 · 目标")
        XCTAssertNil(PendingRequestRow.detail(targetName: nil, sessionTitle: nil))
        let suite = "com.mycodex.mobile.tests.recentTitle." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let recents = RecentSessionStore(defaults: defaults)
        // Older than the three most recent, but still the last office conversation of the target.
        recents.record(RecentSession(target: "t", targetName: "电脑", mode: RemoteMode.office.rawValue, workspace: nil, workspaceName: nil,
                                     session: "office-session", title: "办公会话"), account: "a")
        for index in 0..<3 {
            recents.record(RecentSession(target: "other", targetName: "另一台", mode: RemoteMode.coding.rawValue, workspace: nil,
                                         workspaceName: nil, session: "s\(index)", title: "其他 \(index)"), account: "a")
        }
        XCTAssertEqual(recents.sessionTitle(account: "a", target: "t", session: "office-session"), "办公会话")
        XCTAssertNil(recents.sessionTitle(account: "a", target: "other", session: "office-session"), "Another target's conversation")
        XCTAssertNil(recents.sessionTitle(account: "b", target: "t", session: "office-session"), "Another account")
        XCTAssertNil(recents.sessionTitle(account: "a", target: "t", session: nil))
    }

    /// Android closes the dialog over the chat once its request completes; so does the sheet.
    func testPresentedRequestClosesWhenTheRequestCompletes() async throws {
        let gateway = InteractionGateway()
        await gateway.setSnapshot([Self.detailedApproval("closing", details: "合成命令")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let host = try SceneWindow(UIViewController())
        defer { host.close() }
        let detail = InteractionDetailViewController(request: try XCTUnwrap(store.requests.first), store: store)
        host.root.present(UINavigationController(rootViewController: detail), animated: false)
        await eventually { detail.isViewLoaded && detail.view.window != nil && host.root.transitionCoordinator == nil }
        XCTAssertNotNil(host.root.presentedViewController)
        await gateway.emit(InteractionFixtures.completed("closing"))
        await eventually(timeout: 2) { host.root.presentedViewController == nil }
    }

    /// A request the host changes or finishes while its page is open: over the chat the status
    /// never points to a list, and the answers for the unseen text stay disabled.
    func testRequestOverChatExplainsAnUpdateOrCompletionWithoutAList() async throws {
        let gateway = InteractionGateway()
        let first = Self.detailedApproval("changing", details: "合成命令")
        await gateway.setSnapshot([first])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let original = try XCTUnwrap(store.requests.first)
        let detail = InteractionDetailViewController(request: original, store: store)
        let window = Self.window(UINavigationController(rootViewController: detail))
        defer { window.isHidden = true; window.rootViewController = nil }
        let status = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-status" } as? UILabel)
        let allow = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-choice-allow_once" } as? UIButton)
        XCTAssertTrue(allow.isEnabled)

        var payload = try XCTUnwrap(first.payload.objectValue)
        payload["questionText"] = .string("已更改的合成检查")
        await gateway.emit(RemoteEvent(eventType: "approval.requested", payload: .object(payload)))
        await eventually { status.text == "主机已更新该请求。请选择“稍后处理”，再从会话重新打开。" }
        XCTAssertFalse(allow.isEnabled, "The changed text has not been shown")
        XCTAssertFalse(status.text?.contains("列表") ?? true)

        // Not presented here, so the page stays and says the request is done (presented, it closes).
        await gateway.emit(InteractionFixtures.completed("changing"))
        await eventually { status.text == "该请求已处理或已失效。" }
    }

    /// Long details stop growing at most of the screen and scroll inside, so the answers stay reachable.
    func testLongRequestDetailsScrollInsideABoundedBox() async throws {
        let gateway = InteractionGateway()
        let long = (1...400).map { "第 \($0) 行合成详情" }.joined(separator: "\n")
        await gateway.setSnapshot([Self.detailedApproval("long", details: long)])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let detail = InteractionDetailViewController(request: try XCTUnwrap(store.requests.first), store: store)
        let window = Self.window(UINavigationController(rootViewController: detail))
        defer { window.isHidden = true; window.rootViewController = nil }
        let details = try XCTUnwrap(Self.views(in: detail.view).first { $0.accessibilityIdentifier == "interaction-details" } as? UITextView)
        let limit = max(200, (detail.view.safeAreaLayoutGuide.layoutFrame.height * 0.6).rounded())
        XCTAssertEqual(details.frame.height, limit, accuracy: 1)
        XCTAssertTrue(details.isScrollEnabled)
        XCTAssertGreaterThan(details.sizeThatFits(CGSize(width: details.bounds.width, height: .greatestFiniteMagnitude)).height, details.frame.height)
    }

    private static func detailedApproval(_ id: String, details: String, session: String = "session-raw-id") -> RemoteEvent {
        RemoteEvent(eventType: "approval.requested", payload: .object([
            "requestId": .string(id), "sessionId": .string(session), "title": .string("审批请求"),
            "questionText": .string("是否允许运行合成检查？"), "summaryText": .string("合成命令摘要"), "detailsText": .string(details)]))
    }
    private static func window(_ root: UIViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = root; window.isHidden = false
        root.view.frame = window.bounds
        for _ in 0..<3 { root.view.setNeedsLayout(); root.view.layoutIfNeeded() }
        return window
    }
    private static func views(in view: UIView) -> [UIView] { [view] + view.subviews.flatMap { views(in: $0) } }
    /// Label and text-view texts in layout order, without the buttons' own labels.
    private static func texts(in view: UIView) -> [String] {
        if view is UIButton { return [] }
        if let label = view as? UILabel { return label.text.map { [$0] } ?? [] }
        if let text = view as? UITextView { return [text.text ?? ""] }
        return view.subviews.flatMap { texts(in: $0) }
    }
    private static func button(_ title: String, in view: UIView) -> UIButton? {
        views(in: view).compactMap { $0 as? UIButton }.first { $0.configuration?.title == title }
    }

    private func eventually(timeout: Double = 1, _ predicate: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<Int(timeout * 200) {
            if predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Interaction state did not settle", file: file, line: line)
    }
}

private enum InteractionFixtures {
    static func event(_ id: String, kind: InteractionKind = .approval) -> RemoteEvent {
        var payload: [String: JSONValue] = ["requestId": .string(id), "title": .string(kind.title), "questionText": .string("是否允许合成操作？")]
        switch kind {
        case .approval:
            payload["decisions"] = .array([.object(["id": .string("allow_once"), "enabled": .bool(true)]), .object(["id": .string("decline"), "enabled": .bool(true)])])
        case .plan:
            payload["threadId"] = .string("thread-synthetic"); payload["planText"] = .string("合成计划")
            payload["actions"] = .array([.object(["id": .string("execute")]), .object(["id": .string("continue")])])
        case .unsupported: break
        case .tool:
            payload["questions"] = .array([
                .object(["id": .string("choice"), "question": .string("请选择"), "options": .array([.object(["label": .string("A"), "value": .string("a")]), .object(["label": .string("B"), "value": .string("b")])])]),
                .object(["id": .string("free"), "question": .string("请输入"), "isSecret": .bool(true)])])
        }
        return RemoteEvent(eventType: kind.requestedEvent, payload: .object(payload))
    }
    static func request(_ id: String, kind: InteractionKind = .approval) throws -> PendingInteraction { try XCTUnwrap(PendingInteraction.parse(event(id, kind: kind))) }
    static func completed(_ id: String, kind: InteractionKind = .approval) -> RemoteEvent {
        RemoteEvent(eventType: kind.completedEvent, payload: .object(["requestId": .string(id)]))
    }
}

private actor InteractionGateway: RemoteGateway {
    private var snapshot: [RemoteEvent] = []
    private var responseHeld = false
    private var snapshotHeld = false
    private var responseFailure: TransportError?
    private var snapshotFailure: TransportError?
    private var streams: [AsyncStream<RemoteEvent>.Continuation] = []
    private var responseContinuation: CheckedContinuation<RemoteEvent, any Error>?
    private var snapshotContinuation: CheckedContinuation<RemoteEvent, any Error>?
    private var responseWaiter: CheckedContinuation<Void, Never>?
    private var snapshotWaiter: CheckedContinuation<Void, Never>?
    private(set) var responseCount = 0
    func setSnapshot(_ events: [RemoteEvent]) { snapshot = events }
    func holdResponses(_ held: Bool) { responseHeld = held }
    func holdSnapshots(_ held: Bool) { snapshotHeld = held }
    func failResponses(_ failure: TransportError) { responseFailure = failure }
    func failSnapshots(_ failure: TransportError) { snapshotFailure = failure }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { streams.append($0) } }
    func emit(_ event: RemoteEvent) { streams.forEach { $0.yield(event) } }
    func finishEvents() { streams.forEach { $0.finish() }; streams.removeAll() }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "interaction.pending.list" {
            if let snapshotFailure { throw snapshotFailure }
            if snapshotHeld {
                return try await withCheckedThrowingContinuation { continuation in
                    snapshotContinuation = continuation; snapshotWaiter?.resume(); snapshotWaiter = nil
                }
            }
            return snapshotResponse()
        }
        responseCount += 1
        if responseHeld {
            return try await withCheckedThrowingContinuation { continuation in
                responseContinuation = continuation; responseWaiter?.resume(); responseWaiter = nil
            }
        }
        if let responseFailure { throw responseFailure }
        throw TransportError.invalidResponse
    }
    func waitForResponseRequest() async {
        if responseContinuation != nil { return }
        await withCheckedContinuation { responseWaiter = $0 }
    }
    func waitForSnapshotRequest() async {
        if snapshotContinuation != nil { return }
        await withCheckedContinuation { snapshotWaiter = $0 }
    }
    func finishResponse(_ result: Result<RemoteEvent, any Error>) {
        responseContinuation?.resume(with: result); responseContinuation = nil
    }
    func finishSnapshot() { snapshotContinuation?.resume(returning: snapshotResponse()); snapshotContinuation = nil }
    private func snapshotResponse() -> RemoteEvent {
        RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array(snapshot.map {
            .object(["eventType": .string($0.eventType), "payload": $0.payload])
        })]))
    }
}

@MainActor
private final class InteractionTestScope { var current = true }

/// A window on the test host's scene, so pages can present and appear.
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
