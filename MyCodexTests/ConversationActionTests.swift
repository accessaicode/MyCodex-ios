import XCTest
@testable import MyCodex

@MainActor
final class ConversationActionTests: XCTestCase {
    func testCreateUsesHostReturnedIdentityAndTitleInBothModes() async throws {
        for mode in RemoteMode.allCases {
            let gateway = ActionGateway(create: .success(RemoteEvent(eventType: mode.command("session.created"), payload: .object([
                "session": .object(["id": .string("host-created-id"), "workspaceId": .string("workspace"), "title": .string("主机规范化名称")])]))))
            let result = try await ConversationRepository(gateway: gateway, mode: mode).create(workspace: "workspace", title: "输入名称")
            XCTAssertEqual(result.id, "host-created-id"); XCTAssertEqual(result.title, "主机规范化名称")
            XCTAssertEqual(result.workspaceID, "workspace")
            let commands = await gateway.commands
            XCTAssertEqual(commands.count, 1); XCTAssertEqual(commands[0].type, mode.command("session.create"))
            XCTAssertEqual(commands[0].payload["workspaceId"].stringValue, "workspace")
            XCTAssertEqual(commands[0].payload["title"].stringValue, "输入名称")
        }
    }

    func testCreateRejectsMissingIdentityWrongEventAndRemoteError() async throws {
        let cases: [(RemoteEvent, TransportError)] = [
            (RemoteEvent(eventType: "coding.session.created"), .invalidResponse),
            (RemoteEvent(eventType: "coding.session.created", payload: .object(["session": .object(["id": .string("")])])), .invalidResponse),
            (RemoteEvent(eventType: "office.session.created", payload: .object(["session": .object(["id": .string("wrong-mode")])])), .invalidResponse),
            (RemoteEvent(eventType: "coding.session.created", payload: .object(["session": .object(["id": .string("must-not-open")])]), errorCode: "host_busy"), .remote("host_busy"))]
        for (event, expected) in cases {
            let gateway = ActionGateway(create: .success(event))
            do { _ = try await ConversationRepository(gateway: gateway, mode: .coding).create(workspace: "workspace", title: "名称"); XCTFail("Must not open an unverified creation result") }
            catch { XCTAssertEqual(error as? TransportError, expected) }
            let commands = await gateway.commands; XCTAssertEqual(commands.count, 1)
        }
    }

    func testLostCreateResponseCanBeReconciledByListingWithoutRepeatingCreate() async throws {
        let gateway = ActionGateway(create: .failure(.timeout))
        let repository = ConversationRepository(gateway: gateway, mode: .coding)
        do { _ = try await repository.create(workspace: "workspace", title: "可能已创建"); XCTFail("Response was lost") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let sessions = try await repository.conversations(workspace: "workspace")
        XCTAssertEqual(sessions.map(\.id), ["host-created-id"])
        let commands = await gateway.commands
        XCTAssertEqual(commands.map(\.type), ["coding.session.create", "coding.sessions.list"])
    }

    func testStopRequiresExplicitSuccessAndPreservesHostExplanation() async throws {
        for mode in RemoteMode.allCases {
            let explanation = "已请求停止，已发生的文件修改保留。"
            let gateway = ActionGateway(stop: .success(RemoteEvent(eventType: mode.command("session.stop.result"), payload: .object(["stopped": .bool(true), "statusText": .string(explanation)]))))
            let status = try await ConversationRepository(gateway: gateway, mode: mode).stop(session: "source")
            XCTAssertEqual(status, explanation)
            let commands = await gateway.commands
            XCTAssertEqual(commands.count, 1); XCTAssertEqual(commands[0].type, mode.command("session.stop"))
            XCTAssertEqual(commands[0].payload["sessionId"].stringValue, "source")
        }
        let failures: [Result<RemoteEvent, TransportError>] = [
            .success(RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .bool(false)]))),
            .success(RemoteEvent(eventType: "coding.session.stop.result")),
            .success(RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .string("true")]))),
            .success(RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .bool(true)]), errorCode: "host_busy")),
            .failure(.network)]
        for response in failures {
            let gateway = ActionGateway(stop: response)
            do { _ = try await ConversationRepository(gateway: gateway, mode: .coding).stop(session: "source"); XCTFail("Stop was not confirmed") }
            catch { XCTAssertTrue(error is TransportError) }
            let commands = await gateway.commands; XCTAssertEqual(commands.count, 1, "No automatic stop retry")
        }
    }

    func testFailedStopLeavesGeneratingStateAndDraftIntact() async throws {
        for response in [Result<RemoteEvent, TransportError>.success(RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .bool(false)]))), .failure(.timeout)] {
            let gateway = ActionGateway(stop: response)
            let fixture = try await makeState(gateway)
            defer { fixture.close() }
            XCTAssertTrue(fixture.state.generating)
            await fixture.state.stopGeneration()
            XCTAssertTrue(fixture.state.generating); XCTAssertNotNil(fixture.state.errorText)
            XCTAssertEqual(fixture.state.text, "未发送草稿")
            let saved = try await fixture.drafts.load(fixture.state.key)
            XCTAssertEqual(saved.text, "未发送草稿"); XCTAssertNil(saved.submission)
            let commands = await gateway.commands
            XCTAssertEqual(commands.filter { $0.type == "coding.session.stop" }.count, 1)
            XCTAssertFalse(commands.contains { $0.type == "coding.message.send" })
        }
    }

    func testAcceptedStopRechecksAuthoritativeStateInsteadOfAssumingGenerationEnded() async throws {
        let gateway = ActionGateway(stop: .success(RemoteEvent(eventType: "coding.session.stop.result", payload: .object(["stopped": .bool(true)]))))
        let fixture = try await makeState(gateway)
        defer { fixture.close() }
        await fixture.state.stopGeneration()
        XCTAssertTrue(fixture.state.generating, "The first post-stop host snapshot still reports execution")
        await gateway.setGenerating(false)
        await fixture.state.refresh()
        XCTAssertFalse(fixture.state.generating)
        XCTAssertEqual(fixture.state.text, "未发送草稿")
        let saved = try await fixture.drafts.load(fixture.state.key)
        XCTAssertEqual(saved.text, "未发送草稿")
        let commands = await gateway.commands
        XCTAssertEqual(commands.filter { $0.type == "coding.session.stop" }.count, 1)
    }

    private func makeState(_ gateway: ActionGateway) async throws -> ActionStateFixture {
        let drafts = DraftStore(files: MemoryDraftFiles())
        let suite = "com.mycodex.mobile.action-tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let conversation = try Conversation(.object(["id": .string("source"), "workspaceId": .string("workspace")]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: conversation, mode: .coding,
            binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString), drafts: drafts,
            preferences: LocalPreferences(defaults: defaults), isCurrent: { true })
        try await drafts.edit(state.key, text: "未发送草稿", inputItems: [])
        await state.start()
        return ActionStateFixture(state: state, drafts: drafts, defaults: defaults, suite: suite)
    }
}

@MainActor
private struct ActionStateFixture {
    let state: ConversationState
    let drafts: DraftStore
    let defaults: UserDefaults
    let suite: String
    func close() { state.stopObserving(); defaults.removePersistentDomain(forName: suite) }
}

private actor ActionGateway: RemoteGateway {
    let create: Result<RemoteEvent, TransportError>
    let stop: Result<RemoteEvent, TransportError>
    private var generating = true
    private(set) var commands: [RemoteCommand] = []
    init(create: Result<RemoteEvent, TransportError> = .failure(.invalidResponse), stop: Result<RemoteEvent, TransportError> = .failure(.invalidResponse)) {
        self.create = create; self.stop = stop
    }
    func setGenerating(_ value: Bool) { generating = value }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        if command.type.hasSuffix("session.create") { return try create.get() }
        if command.type.hasSuffix("session.stop") { return try stop.get() }
        if command.type == "coding.sessions.list" {
            return RemoteEvent(eventType: "coding.sessions.list.result", payload: .object(["sessions": .array([.object(["id": .string("host-created-id"), "workspaceId": .string("workspace")])])]))
        }
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        }
        if command.type == "coding.messages.list" {
            return RemoteEvent(eventType: "coding.messages.list.result", payload: .object(["messages": .array([]), "generating": .bool(generating)]))
        }
        throw TransportError.remote("unsupported_command")
    }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}
