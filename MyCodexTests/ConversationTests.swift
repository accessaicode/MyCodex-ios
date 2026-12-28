import XCTest
@testable import MyCodex

final class ConversationTests: XCTestCase {
    func testTenThousandMessagesStayInBoundedPagesAndPreserveCursors() throws {
        var window = MessageWindow()
        for page in 0..<100 {
            try window.merge(makePage(start: page * 100, count: 100), direction: page == 0 ? .replace : .newer)
            XCTAssertLessThanOrEqual(window.visibleMessages.count, 500)
            XCTAssertLessThanOrEqual(window.pages.count, 5)
        }
        XCTAssertEqual(window.visibleMessages.first?.id, "9500")
        XCTAssertEqual(window.visibleMessages.last?.id, "9999")
        XCTAssertEqual(window.older, "before-9500")
    }
    func testOverlapUsesStableIDsAndUpdatedVersions() throws {
        var window = MessageWindow()
        try window.merge(makePage(start: 0, count: 100), direction: .replace)
        try window.merge(makePage(start: 50, count: 100, text: "更新"), direction: .newer)
        XCTAssertEqual(window.messages.count, 150)
        XCTAssertEqual(window.visibleMessages.first(where: { $0.id == "50" })?.content, "更新")
        XCTAssertThrowsError(try window.merge(makePage(start: 150, count: 100, revision: "changed"), direction: .newer))
        XCTAssertEqual(window.messages.count, 150)
    }
    func testProtectedReadingPagePreventsEvictionAndKeepsWindowAtomic() throws {
        var window = MessageWindow()
        for page in 0..<5 { try window.merge(makePage(start: page * 100, count: 100), direction: page == 0 ? .replace : .newer) }
        XCTAssertThrowsError(try window.merge(makePage(start: 500, count: 100), direction: .newer, protecting: ["0"]))
        XCTAssertEqual(window.messages.first?.id, "0")
        XCTAssertEqual(window.messages.last?.id, "499")
    }
    func testLargeTextBudgetIncludesRetainedPageCopies() throws {
        var window = MessageWindow()
        for page in 0..<10 { try window.merge(makePage(start: page * 100, count: 100, text: String(repeating: "x", count: 64 * 1024)), direction: page == 0 ? .replace : .newer) }
        XCTAssertEqual(window.pages.count, 1)
        XCTAssertEqual(window.messages.count, 100)
    }
    func testLatestAssistantUsesHostValueOrTailFallback() throws {
        let messages: JSONValue = .array([.object(["id": .string("a1"), "role": .string("assistant")]), .object(["id": .string("u1"), "role": .string("user")])])
        XCTAssertEqual(try MessagePage(.object(["messages": messages])).latestAssistantMessageID, "a1")
        XCTAssertEqual(try MessagePage(.object(["messages": messages, "latestAssistantMessageId": .string("host")])).latestAssistantMessageID, "host")
        XCTAssertNil(try MessagePage(.object(["messages": messages, "hasNewer": .bool(true), "newerCursor": .string("n")])).latestAssistantMessageID,
                     "A page that does not reach the tail cannot name the latest answer")
        XCTAssertEqual(try MessagePage(.object(["messages": messages, "latestAssistantMessageId": .string(" ")])).latestAssistantMessageID, "a1")
        var window = MessageWindow()
        try window.merge(MessagePage(.object(["messages": messages, "latestAssistantMessageId": .string("tail")])), direction: .replace)
        XCTAssertEqual(window.latestAssistantMessageID, "tail")
    }
    func testCapabilityTimeoutIsNotCachedAsLegacy() async throws {
        let gateway = ConversationGateway()
        await gateway.setFailCapabilities(true)
        let repository = ConversationRepository(gateway: gateway, mode: .office)
        do { _ = try await repository.page(session: "s"); XCTFail("Expected timeout") } catch {}
        await gateway.setFailCapabilities(false)
        let page = try await repository.page(session: "s")
        XCTAssertFalse(page.legacy)
        let commands = await gateway.commands
        XCTAssertEqual(commands.filter { $0.type == "host.capabilities.get" }.count, 2)
        XCTAssertEqual(commands.last?.type, "office.messages.list")
        XCTAssertEqual(commands.last?.payload["pagingVersion"].intValue, 1)
    }
    func testFullContentCapabilityIsIndependentFromPagination() async throws {
        let gateway = ConversationGateway()
        await gateway.setCapabilities(["conversation.messages.pagination.v1"])
        let repository = ConversationRepository(gateway: gateway, mode: .coding)
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true)]))
        do { _ = try await repository.content(session: "s", message: message, cursor: nil); XCTFail("Expected unsupported") }
        catch { XCTAssertEqual(error as? TransportError, .remote("content_not_supported")) }
    }
    func testChunkReaderReadsBeyondTwoMiBWithoutAccumulationAndCanReturnToStart() async throws {
        let gateway = ConversationGateway()
        await gateway.setChunkCount(140)
        let repository = ConversationRepository(gateway: gateway, mode: .coding)
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(140 * 256 * 1024)]))
        let reader = MessageContentReader(repository: repository, session: "s", message: message)
        let last = try await reader.load(index: 139)
        XCTAssertEqual(last.text.utf8.count, 256 * 1024); XCTAssertTrue(last.complete); XCTAssertFalse(last.isFullText)
        let first = try await reader.load(index: 0)
        XCTAssertEqual(first.index, 0); XCTAssertEqual(first.text.utf8.count, 256 * 1024)
    }
    func testReaderRejectsContentVersionChange() async throws {
        let gateway = ConversationGateway(); await gateway.setChunkCount(10)
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("old"), "contentUtf8ByteCount": .int(10 * 256 * 1024)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message)
        do { _ = try await reader.load(index: 0); XCTFail("Must reject version") } catch {}
    }
    func testThrownUnsupportedCapabilitiesUsesLegacyList() async throws {
        let gateway = ConversationGateway(); await gateway.setUnsupportedCapabilities()
        let page = try await ConversationRepository(gateway: gateway, mode: .coding).page(session: "s")
        XCTAssertTrue(page.legacy)
    }
    func testMissingContentVersionIsRejected() async throws {
        let gateway = ConversationGateway(); await gateway.setOmitVersion()
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(256 * 1024)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message)
        do { _ = try await reader.load(index: 0); XCTFail("Must require version") } catch {}
    }
    func testLegacyLargeFullMessageUsesBoundedUnicodeSafePages() async throws {
        let text = String(repeating: "中文🐈", count: 300_000)
        let message = try ConversationMessage(.object(["id": .string("m"), "content": .string(text)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: ConversationGateway(), mode: .coding), session: "s", message: message)
        var collected = "", index = 0
        while true {
            let page = try await reader.load(index: index)
            XCTAssertFalse(page.isFullText); XCTAssertLessThanOrEqual(page.text.utf8.count, 256 * 1024 + 3)
            collected += page.text
            if page.complete { break }; index += 1
        }
        XCTAssertEqual(collected, text)
    }
    func testManagementRequiresAffirmativeOutcomeIncludingMissingFlags() async throws {
        for mode in RemoteMode.allCases {
            for (action, flag) in [("rename", "updated"), ("archive", "removed"), ("delete", "removed")] {
                for value in [JSONValue.bool(false), .null, .string("true")] {
                    let gateway = ManagementGateway(payload: .object([flag: value]))
                    let repository = ConversationRepository(gateway: gateway, mode: mode)
                    do { _ = try await repository.sessionOperation(action: action, session: "source"); XCTFail("A result event alone must not imply success") }
                    catch { XCTAssertEqual(error as? TransportError, value == .bool(false) ? .remote("operation_not_completed") : .invalidResponse) }
                    let count = await gateway.commands.count; XCTAssertEqual(count, 1)
                }
            }
        }
        for action in ["archive", "delete"] {
            for value in [JSONValue.bool(false), .null] {
                let repository = ConversationRepository(gateway: ManagementGateway(payload: .object(["removed": value])), mode: .coding)
                do { _ = try await repository.workspaceOperation(action: action, workspace: "project"); XCTFail("The project was not removed") }
                catch { XCTAssertEqual(error as? TransportError, value == .bool(false) ? .remote("operation_not_completed") : .invalidResponse) }
            }
        }
        for action in ["compact", "fork"] {
            for value in [JSONValue.bool(false), .null] {
                let gateway = ManagementGateway(payload: .object(["accepted": value, "createdSession": .object(["id": .string("new")])]))
                let repository = ConversationRepository(gateway: gateway, mode: .coding)
                do { _ = try await repository.sessionOperation(action: action, session: "source"); XCTFail("Even a createdSession must not override a nonaccepted result") }
                catch { XCTAssertEqual(error as? TransportError, value == .bool(false) ? .remote("operation_not_completed") : .invalidResponse) }
            }
        }
    }
    func testManagementAcceptsAffirmativeCurrentAndLegacyResultShapes() async throws {
        for mode in RemoteMode.allCases {
            for (action, flag) in [("rename", "updated"), ("archive", "removed"), ("delete", "removed")] {
                for metadata in [false, true] {
                    var response: [String: JSONValue] = [flag: .bool(true)]
                    if metadata { response["sessionId"] = .string("source"); response["action"] = .string(action) }
                    let gateway = ManagementGateway(payload: .object(response))
                    let repository = ConversationRepository(gateway: gateway, mode: mode)
                    _ = try await repository.sessionOperation(action: action, session: "source", extra: ["title": .string("新名称"), "deleteLocalHistory": .bool(false)])
                    let commands = await gateway.commands
                    XCTAssertEqual(commands.count, 1); XCTAssertEqual(commands[0].type, mode.command("session." + action))
                    XCTAssertEqual(commands[0].payload["sessionId"].stringValue, "source")
                    XCTAssertEqual(commands[0].payload["deleteLocalHistory"].boolValue, false)
                }
            }
        }
        let gateway = ManagementGateway(payload: .object(["removed": .bool(true), "workspaceId": .string("project"), "action": .string("delete")]))
        _ = try await ConversationRepository(gateway: gateway, mode: .coding).workspaceOperation(action: "delete", workspace: "project")
        let commands = await gateway.commands
        let command = try XCTUnwrap(commands.first)
        XCTAssertEqual(command.type, "coding.workspace.delete"); XCTAssertEqual(command.payload["deleteLocalHistory"].boolValue, false)
    }
    func testManagementRejectsConflictingTargetAndAction() async throws {
        for (action, flag) in [("rename", "updated"), ("delete", "removed"), ("compact", "accepted")] {
            for conflicting in ["sessionId", "action"] {
                let payload: [String: JSONValue] = [flag: .bool(true), "sessionId": .string(conflicting == "sessionId" ? "another-session" : "source"), "action": .string(conflicting == "action" ? "another-action" : action)]
                let repository = ConversationRepository(gateway: ManagementGateway(payload: .object(payload)), mode: .coding)
                do { _ = try await repository.sessionOperation(action: action, session: "source"); XCTFail("Mismatched operation identity") }
                catch { XCTAssertEqual(error as? TransportError, .invalidResponse) }
            }
        }
        for conflicting in ["workspaceId", "action"] {
            let payload: [String: JSONValue] = ["removed": .bool(true), "workspaceId": .string(conflicting == "workspaceId" ? "another-project" : "project"), "action": .string(conflicting == "action" ? "archive" : "delete")]
            let repository = ConversationRepository(gateway: ManagementGateway(payload: .object(payload)), mode: .coding)
            do { _ = try await repository.workspaceOperation(action: "delete", workspace: "project"); XCTFail("Mismatched project operation") }
            catch { XCTAssertEqual(error as? TransportError, .invalidResponse) }
        }
    }
    func testForkRequiresCreatedSessionAndPreservesFullOrFromTurnCommand() async throws {
        for created in [JSONValue.null, .object([:]), .object(["id": .string("")])] {
            let repository = ConversationRepository(gateway: ManagementGateway(payload: .object(["accepted": .bool(true), "createdSession": created])), mode: .coding)
            do { _ = try await repository.sessionOperation(action: "fork", session: "source"); XCTFail("A fork needs the host-created target") }
            catch { XCTAssertEqual(error as? TransportError, .invalidResponse) }
        }
        for forkMode in ["full", "fromTurn"] {
            let gateway = ManagementGateway(payload: .object(["accepted": .bool(true), "sessionId": .string("source"), "action": .string("fork"), "createdSession": .object(["id": .string("created"), "workspaceId": .string("project")])]))
            let repository = ConversationRepository(gateway: gateway, mode: .coding)
            let result = try await repository.sessionOperation(action: "fork", session: "source", extra: ["mode": .string(forkMode), "turnId": .string("turn-7"), "switchToCreatedSession": .bool(false)])
            XCTAssertEqual(try Conversation(result["createdSession"]).id, "created")
            let commands = await gateway.commands
            XCTAssertEqual(commands.count, 1); XCTAssertEqual(commands[0].payload["mode"].stringValue, forkMode)
            XCTAssertEqual(commands[0].payload["turnId"].stringValue, "turn-7")
            XCTAssertEqual(commands[0].payload["switchToCreatedSession"].boolValue, false)
        }
    }
    func testOfficeRejectsCodingOnlyManagementBeforeSending() async throws {
        let gateway = ManagementGateway(payload: .object(["accepted": .bool(true), "removed": .bool(true)]))
        let repository = ConversationRepository(gateway: gateway, mode: .office)
        for action in ["fork", "compact"] {
            do { _ = try await repository.sessionOperation(action: action, session: "source"); XCTFail("Coding-only operation") }
            catch { XCTAssertEqual(error as? TransportError, .remote("unsupported_command")) }
        }
        do { _ = try await repository.workspaceOperation(action: "delete", workspace: "project"); XCTFail("Office cannot manage projects") }
        catch { XCTAssertEqual(error as? TransportError, .remote("unsupported_command")) }
        let commands = await gateway.commands; XCTAssertTrue(commands.isEmpty)
    }
    func testManagementResponseLossNeverRepeatsMutation() async throws {
        let gateway = ManagementGateway(payload: .null, failure: .timeout)
        let repository = ConversationRepository(gateway: gateway, mode: .coding)
        do { _ = try await repository.sessionOperation(action: "compact", session: "source"); XCTFail("Expected uncertain response") }
        catch { XCTAssertEqual(error as? TransportError, .timeout) }
        let count = await gateway.commands.count; XCTAssertEqual(count, 1)
    }
    private func makePage(start: Int, count: Int, text: String = "合成消息", revision: String = "v") throws -> MessagePage {
        try MessagePage(.object(["messages": .array((start..<(start + count)).map { .object(["id": .string(String($0)), "content": .string(text)]) }),
            "olderCursor": .string("before-\(start)"), "newerCursor": .string("after-\(start + count)"), "hasOlder": .bool(start > 0), "hasNewer": .bool(true), "historyRevision": .string(revision)]))
    }
}

private actor ManagementGateway: RemoteGateway {
    let payload: JSONValue
    let failure: TransportError?
    private(set) var commands: [RemoteCommand] = []
    init(payload: JSONValue, failure: TransportError? = nil) { self.payload = payload; self.failure = failure }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        if let failure { throw failure }
        let mode = command.type.hasPrefix("office.") ? "office" : "coding"
        let suffix = command.type.contains(".workspace.") ? "workspace.operation.result" :
            ["coding.session.fork", "coding.session.compact"].contains(command.type) ? "session.thread.operation.result" : "session.operation.result"
        return RemoteEvent(eventType: mode + "." + suffix, payload: payload)
    }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}

actor ConversationGateway: RemoteGateway {
    private(set) var commands: [RemoteCommand] = []
    private var capabilities = ["conversation.messages.pagination.v1", "conversation.message.contentChunks.v1"]
    private var failCapabilities = false
    private var unsupportedCapabilities = false
    private var omitVersion = false
    private var chunkCount = 1
    func setUnsupportedCapabilities() { unsupportedCapabilities = true }
    func setOmitVersion() { omitVersion = true }
    func setCapabilities(_ values: [String]) { capabilities = values }
    func setFailCapabilities(_ value: Bool) { failCapabilities = value }
    func setChunkCount(_ count: Int) { chunkCount = count }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        commands.append(command)
        if command.type == "host.capabilities.get" {
            if failCapabilities { throw TransportError.timeout }
            if unsupportedCapabilities { throw TransportError.remote("unsupported_command") }
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array(capabilities.map(JSONValue.string))]))
        }
        if command.type.hasSuffix("messages.list") {
            return RemoteEvent(eventType: command.type + ".result", payload: .object(["messages": .array([]), "generating": .bool(false)]))
        }
        if command.type.hasSuffix("message.content.read") {
            let index = Int(command.payload["cursor"].stringValue ?? "0") ?? 0
            return RemoteEvent(eventType: "coding.message.content.result", payload: .object(["sessionId": command.payload["sessionId"], "messageId": command.payload["messageId"], "text": .string(String(repeating: "x", count: 256 * 1024)), "contentVersion": omitVersion ? .null : .string("v"), "nextCursor": index + 1 < chunkCount ? .string(String(index + 1)) : .null, "loadedUtf8Bytes": .int(Int64(index + 1) * 256 * 1024), "totalUtf8Bytes": .int(Int64(chunkCount) * 256 * 1024), "complete": .bool(index + 1 == chunkCount)]))
        }
        throw TransportError.remote("unsupported_command")
    }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}
