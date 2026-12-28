import XCTest
@testable import MyCodex

@MainActor
final class SendResultTests: XCTestCase {
    func testMalformedOrMismatchedAcknowledgementPreservesUncertainDraftAndNeverResends() async throws {
        let responses: [JSONValue] = [.object([:]), .object(["accepted": .string("true")]), .object(["accepted": .int(1)]),
            .object(["accepted": .bool(true), "sessionId": .string("another-session")]),
            .object(["accepted": .bool(true), "operationId": .string("another-operation")])]
        for response in responses {
            let gateway = SendResultGateway(response: response)
            let (state, drafts) = try makeState(gateway)
            state.edit(text: "结果未知时必须保留")
            await state.send()
            XCTAssertEqual(state.submission?.status, .uncertain)
            XCTAssertEqual(state.text, "结果未知时必须保留")
            let saved = try await drafts.load(state.key)
            XCTAssertEqual(saved.text, state.text); XCTAssertEqual(saved.submission?.status, .uncertain)
            // Sending again stays possible; the identical message keeps its operation ID.
            await state.refresh(); await state.send()
            let sends = await gateway.sends; XCTAssertEqual(sends, 2)
            let operations = await gateway.operations
            XCTAssertEqual(Set(operations).count, 1, "A resend after an uncertain result reuses the operation")
            XCTAssertEqual(state.submission?.status, .uncertain)
            state.stopObserving()
        }
    }

    func testExplicitRefusalPreservesNewerDraftAndReportsRejection() async throws {
        let submitted = XCTestExpectation(description: "send suspended awaiting acknowledgement")
        let gateway = SendResultGateway(response: .object(["accepted": .bool(false)]), submitted: submitted)
        let (state, drafts) = try makeState(gateway)
        state.edit(text: "已经提交的文本")
        let send = Task { await state.send() }
        let observed = await XCTWaiter.fulfillment(of: [submitted], timeout: 10)
        guard observed == .completed else {
            await gateway.release(); await send.value
            XCTFail("Submission did not reach the fake host"); return
        }
        state.edit(text: "等待时新增的文本")
        await gateway.release(); await send.value
        XCTAssertEqual(state.submission?.status, .rejected)
        XCTAssertEqual(state.text, "等待时新增的文本")
        XCTAssertNotNil(state.errorText)
        let saved = try await drafts.load(state.key)
        XCTAssertEqual(saved.text, state.text); XCTAssertEqual(saved.submission?.status, .rejected)
        let sends = await gateway.sends; XCTAssertEqual(sends, 1)
        state.stopObserving()
    }

    func testExplicitAcceptanceWithMatchingOrOmittedOptionalIDsClearsSubmittedDraft() async throws {
        for echoIdentity in [false, true] {
            let gateway = SendResultGateway(response: .object(["accepted": .bool(true)]), echoIdentity: echoIdentity)
            let (state, drafts) = try makeState(gateway)
            state.edit(text: "只清除确认接受的草稿")
            await state.send()
            XCTAssertEqual(state.submission?.status, .accepted); XCTAssertEqual(state.text, "")
            let saved = try await drafts.load(state.key)
            XCTAssertEqual(saved.text, ""); XCTAssertEqual(saved.submission?.status, .accepted)
            let sends = await gateway.sends; XCTAssertEqual(sends, 1)
            state.stopObserving()
        }
    }

    func testUnknownOutcomeCodesStayUncertainAndOtherRefusalsAreFriendlyRejections() async throws {
        for code in ["request_timeout", "operation_outcome_unknown"] {
            let gateway = SendResultGateway(response: .object([:]), errorCode: code)
            let (state, _) = try makeState(gateway)
            state.edit(text: "结果待确认")
            await state.send()
            XCTAssertEqual(state.submission?.status, .uncertain, code)
            XCTAssertEqual(state.errorText, "发送结果待确认，请查看此设备的最新历史后再决定是否发送。")
            XCTAssertEqual(state.text, "结果待确认")
            state.stopObserving()
        }
        let gateway = SendResultGateway(response: .object([:]), errorCode: "operation_conflict")
        let (state, _) = try makeState(gateway)
        state.edit(text: "主机拒绝")
        await state.send()
        XCTAssertEqual(state.submission?.status, .rejected)
        XCTAssertEqual(state.errorText, "发送失败：电脑记录的操作内容不同。请刷新会话并核对当前状态。")
        state.stopObserving()
    }

    func testQueuedAcceptanceReportsQueueAndCountsAsRunning() async throws {
        let gateway = SendResultGateway(response: .object(["accepted": .bool(true), "dispatchMode": .string("queue")]))
        let (state, _) = try makeState(gateway)
        state.edit(text: "排队任务")
        await state.send()
        XCTAssertEqual(state.status, "消息已排队")
        XCTAssertTrue(state.generating, "Android treats an accepted send as running")
        XCTAssertTrue(state.awaitingStart)
        // The previous idle history does not end a queued turn.
        await state.refresh()
        XCTAssertTrue(state.generating)
        state.stopObserving()

        let direct = SendResultGateway(response: .object(["accepted": .bool(true), "dispatchMode": .string("direct")]))
        let (other, _) = try makeState(direct)
        other.edit(text: "直接执行")
        await other.send()
        XCTAssertEqual(other.status, "")
        other.stopObserving()
    }

    func testRemoteWriteErrorTextMatchesAndroid() {
        XCTAssertEqual(RemoteErrorText.write("operation_expired"), "这项操作的确认记录已过期。请先到电脑或会话中核对结果。")
        XCTAssertEqual(RemoteErrorText.write("operation_id_required"), "请更新手机端 MyCodex，再尝试操作。")
        XCTAssertEqual(RemoteErrorText.write("host_busy"), "host_busy")
        XCTAssertEqual(RemoteErrorText.write("<script>"), "remote_error", "Unknown codes are sanitized before display")
        XCTAssertEqual(RemoteErrorText.failure("停止", TransportError.remote("operation_conflict")), "停止失败：电脑记录的操作内容不同。请刷新会话并核对当前状态。")
        XCTAssertEqual(RemoteErrorText.threadOperation("分叉", TransportError.remote("session_busy")), "分叉失败：会话正在处理其他请求，请稍后重试。")
        XCTAssertEqual(RemoteErrorText.threadOperation("压缩上下文", TransportError.remote("unsupported_command")), "压缩上下文失败：Windows 端不支持此操作，请先更新 Windows 版 MyCodex。")
        XCTAssertEqual(RemoteErrorText.threadOperation("恢复默认", TransportError.remote("operation_not_available")), "恢复默认失败：Windows 端当前无法执行此操作。")
        // Connection failures read as on Android (`request_timeout`, `connection_*`).
        XCTAssertEqual(RemoteErrorText.failure("新建会话", TransportError.timeout), "新建会话失败：电脑没有及时响应，请稍后重试。")
        XCTAssertEqual(RemoteErrorText.load("项目", TransportError.remote("request_timeout")), "项目加载失败：电脑没有及时响应，请稍后重试。")
        XCTAssertEqual(RemoteErrorText.load("会话", TransportError.disconnected), "会话加载失败：目标尚未连接，请连接后重试。")
        XCTAssertEqual(RemoteErrorText.failure("发送", TransportError.network), "发送失败：与电脑的连接中断，请检查网络后重试。")
        XCTAssertEqual(RemoteErrorText.text("write_lock_denied"), "另一台设备正在操作这台电脑，请稍后重试。")
    }

    private func makeState(_ gateway: SendResultGateway) throws -> (ConversationState, DraftStore) {
        let drafts = DraftStore(files: MemoryDraftFiles())
        let session = try Conversation(.object(["id": .string("source"), "workspaceId": .string("project")]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: session, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString), drafts: drafts, isCurrent: { true })
        return (state, drafts)
    }
}

private actor SendResultGateway: RemoteGateway {
    let response: JSONValue
    let echoIdentity: Bool
    let submitted: XCTestExpectation?
    let errorCode: String?
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var sends = 0
    private(set) var operations: [String] = []
    init(response: JSONValue, echoIdentity: Bool = false, submitted: XCTestExpectation? = nil, errorCode: String? = nil) {
        self.response = response; self.echoIdentity = echoIdentity; self.submitted = submitted; self.errorCode = errorCode
    }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        }
        if command.type == "coding.messages.list" {
            return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(["messages": .array([]), "generating": .bool(false)]))
        }
        guard command.type == "coding.message.send" else { throw TransportError.remote("unsupported_command") }
        sends += 1; operations.append(command.operationID ?? "")
        if let submitted {
            await withCheckedContinuation {
                if released { $0.resume() } else { gate = $0 }
                submitted.fulfill()
            }
        }
        var payload = response.objectValue ?? [:]
        if echoIdentity {
            payload["sessionId"] = command.payload["sessionId"]
            payload["operationId"] = command.operationID.map(JSONValue.string) ?? .null
        }
        return RemoteEvent(eventType: errorCode == nil ? "coding.message.accepted" : "remote.error", payload: .object(payload), errorCode: errorCode)
    }
    func release() { released = true; gate?.resume(); gate = nil }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}
