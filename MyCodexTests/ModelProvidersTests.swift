import XCTest
@testable import MyCodex

/// The computer's model providers (`host.providers.list`, `host.provider.apply`), mirroring
/// Android `ModelProvidersTest`.
@MainActor
final class ModelProvidersTests: XCTestCase {
    func testListParsesOptionalFieldsAndWhichRowsCanSwitch() throws {
        let snapshot = try ModelProvidersRepository.parse(Self.list([
            Self.row("a", current: true), Self.row("b", ["accountLabel": .string("me@example.test")]),
            Self.row("c", ["unavailableReason": .string("api_key_missing")]), Self.row("d", ["changed": .bool(true)], current: true)]))
        XCTAssertEqual(snapshot.providers.map(\.canSwitch), [false, true, false, true])
        XCTAssertEqual(snapshot.current?.id, "a")
        XCTAssertNil(snapshot.providers[0].accountLabel)
        XCTAssertEqual(snapshot.providers.map { ModelProvidersText.detail($0) },
                       ["第三方 API，m", "第三方 API，m，me@example.test", "缺少 API Key，请在电脑上填写，第三方 API，m", "有已保存的更改尚未启用，第三方 API，m"])
        XCTAssertEqual(ModelProvidersText.detail(snapshot.providers[0], outdated: true), "上次读取时为当前，第三方 API，m")
        XCTAssertEqual(ModelProvidersText.status(snapshot, errorCode: nil), "当前提供商：a")
        XCTAssertTrue(ModelProvidersText.status(ModelProvidersSnapshot(reconnectRequired: false, providers: [Self.provider("b")]), errorCode: nil).hasPrefix("暂时无法确认"))
    }

    func testMalformedListIsAnErrorInsteadOfAnEmptyList() async {
        let malformed = await repository { Self.reply($0, "host.providers.list.result", .object([:])) }.load()
        XCTAssertEqual(malformed, .failure(ModelProvidersFailure(code: "providers_not_loaded")))
        let offline = await ModelProvidersRepository(gateway: DisconnectedGateway()).load()
        XCTAssertEqual(offline, .failure(ModelProvidersFailure(code: "connection_unavailable")))
    }

    func testAListRequestTheComputerIsStillAnsweringIsAskedAgain() async throws {
        let host = Host { command, count in
            if count < 3 { throw TransportError.remote("account_busy") }
            return Self.reply(command, "host.providers.list.result", Self.list([Self.row("a")]))
        }
        let loaded = await ModelProvidersRepository(gateway: host, pause: {}).load()
        XCTAssertEqual(try loaded.get().providers.map(\.id), ["a"])
        let busy = await repository { _ in throw TransportError.remote("account_busy") }.load()
        XCTAssertEqual(busy, .failure(ModelProvidersFailure(code: "account_busy")))
    }

    func testEveryTapIsANewOperationForTheVersionOnScreen() async throws {
        let host = Host { command, _ in Self.reply(command, "host.provider.apply.result", .object(["reconnected": .bool(true)])) }
        let repository = ModelProvidersRepository(gateway: host)
        let first = await repository.switchTo(Self.provider("b"))
        XCTAssertEqual(first, .applied(reconnected: true))
        _ = await repository.switchTo(Self.provider("b"))
        let commands = await host.commands
        XCTAssertEqual(commands[0].payload, .object(["providerId": .string("b"), "expectedVersion": .string("v1")]))
        XCTAssertTrue(OperationID.isValid(try XCTUnwrap(commands[0].operationID)))
        XCTAssertNotEqual(commands[0].operationID, commands[1].operationID)
    }

    func testOnlyALostReplyLeavesTheOutcomeOpen() async {
        for error in [TransportError.timeout, .network, .disconnected, .remote("request_timeout"), .remote("operation_outcome_unknown")] {
            let reply = await repository { _ in throw error }.switchTo(Self.provider("b"))
            XCTAssertEqual(reply, .unknown, "\(error)")
        }
        let refused = await repository { _ in throw TransportError.remote("runtime_busy") }.switchTo(Self.provider("b"))
        XCTAssertEqual(refused, .refused("runtime_busy"))
    }

    func testStatusNeverClaimsASwitchTheListContradicts() {
        let target = Self.provider("b")
        func after(_ current: String, reconnect: Bool = false) -> ModelProvidersSnapshot {
            ModelProvidersSnapshot(reconnectRequired: reconnect, providers: ["a", "b"].map { Self.provider($0, current: $0 == current) })
        }
        func text(_ reply: ProviderSwitchReply, _ after: ModelProvidersSnapshot?) -> String { ModelProvidersText.outcome(target, reply, after: after) }
        XCTAssertEqual(text(.applied(reconnected: true), after("b")), "已切换到「b」。")
        XCTAssertEqual(text(.unknown, after("b")), "已切换到「b」。")
        XCTAssertEqual(text(.applied(reconnected: false), after("b")), "已切换到「b」。")
        XCTAssertTrue(text(.applied(reconnected: false), after("b", reconnect: true)).contains("没有重新连接"))
        XCTAssertTrue(text(.applied(reconnected: true), after("a")).contains("仍是「a」"))
        XCTAssertTrue(text(.unknown, after("a")).contains("仍是「a」"))
        XCTAssertTrue(text(.applied(reconnected: true), nil).contains("列表没有刷新成功"))
        XCTAssertTrue(text(.unknown, nil).hasPrefix("没有确认切换结果。列表没有刷新成功"))
        XCTAssertTrue(text(.refused("runtime_busy"), after("a")).hasPrefix("没有切换："))
        XCTAssertFalse(text(.refused("operation_unknown"), nil).contains("没有切换"))
        // Recovery advice follows the newer list.
        XCTAssertTrue(text(.refused("settings_window_open"), after("a", reconnect: true)).contains("重试连接"))
        XCTAssertTrue(text(.refused("reconnect_required"), after("a")).contains("现在已恢复"))
    }

    func testOverlappingRefreshesReadTheListOnceMore() async {
        let gate = Gate()
        let host = Host { command, count in
            if count == 1 { await gate.wait() }
            return Self.reply(command, "host.providers.list.result", Self.list([Self.row(count == 1 ? "a" : "b", current: true)]))
        }
        let model = ModelProvidersModel(repository: ModelProvidersRepository(gateway: host))
        model.refresh()
        await waitUntil { await host.commands.count == 1 }
        model.refresh(); model.refresh()
        await gate.open()
        await waitUntil { !model.loading }
        let count = await host.commands.count
        XCTAssertEqual(count, 2)
        XCTAssertEqual(model.snapshot?.current?.id, "b")
    }

    func testASwitchKeepsRunningForAPageOpenedMeanwhile() async throws {
        let gate = Gate()
        let host = Host { command, _ in
            if command.type == "host.provider.apply" {
                await gate.wait()
                return Self.reply(command, "host.provider.apply.result", .object(["reconnected": .bool(true)]))
            }
            return Self.reply(command, "host.providers.list.result", Self.list([Self.row("a"), Self.row("b", current: true)]))
        }
        let store = ModelProvidersStore()
        let context = RemoteContext(binding: TestBindings.make(), gateway: host, generation: 4)
        store.model(for: context).switchTo(Self.provider("b"))
        await waitUntil { await host.commands.count == 1 }
        let page = ModelProvidersViewController(context: context, store: store)
        page.isCurrent = { true }
        page.loadViewIfNeeded()
        XCTAssertEqual(text(page, 0), ModelProvidersText.switching(Self.provider("b")))
        await gate.open()
        await waitUntil { self.text(page, 0) == "已切换到「b」。" }
        let types = await host.commands.map(\.type)
        XCTAssertEqual(types, ["host.provider.apply", "host.providers.list"])
        // A new connection starts over: the old one's answers no longer arrive.
        XCTAssertNil(store.model(for: RemoteContext(binding: context.binding, gateway: host, generation: 5)).snapshot)
    }

    func testThePageMarksTheCurrentProviderAndSwitchesOnlyToTheVersionShown() async throws {
        let host = Host { command, _ in
            command.type == "host.provider.apply" ? Self.reply(command, "host.provider.apply.result", .object(["reconnected": .bool(true)]))
                : Self.reply(command, "host.providers.list.result", Self.list([Self.row("a", current: true), Self.row("b"),
                                                                              Self.row("c", ["unavailableReason": .string("api_key_missing")])]))
        }
        let page = ModelProvidersViewController(context: RemoteContext(binding: TestBindings.make(), gateway: host, generation: 1), store: ModelProvidersStore())
        page.isCurrent = { true }
        page.loadViewIfNeeded()
        await waitUntil { self.text(page, 0) == "当前提供商：a" }
        let traits = (0..<3).compactMap { cell(page, 1, $0)?.accessibilityTraits }
        XCTAssertTrue(traits[0].contains(.selected))
        XCTAssertFalse(traits[0].contains(.button), "The current provider cannot be switched to")
        XCTAssertTrue(traits[1].contains(.button)); XCTAssertFalse(traits[1].contains(.selected))
        XCTAssertFalse(traits[2].contains(.button))

        // The entry changed at the computer while the question was open.
        page.confirmed(ModelProvider(id: "b", version: "v0", name: "b", kind: nil, model: nil, accountLabel: nil, current: false, changed: false, unavailableReason: nil))
        XCTAssertEqual(text(page, 0), ModelProvidersText.listChanged)
        page.isCurrent = { false }
        XCTAssertEqual(text(page, 0), "电脑尚未连接，连接后会刷新列表。")
        page.confirmed(Self.provider("b"))
        let types = await host.commands.map(\.type)
        XCTAssertEqual(types, ["host.providers.list"], "Nothing is switched")
    }

    func testAnOutdatedListCannotBeSwitchedFrom() async throws {
        let host = Host { command, count in
            if count == 2 { throw TransportError.timeout }
            return Self.reply(command, "host.providers.list.result", Self.list([Self.row("a", current: true), Self.row("b")]))
        }
        let store = ModelProvidersStore(), context = RemoteContext(binding: TestBindings.make(), gateway: host, generation: 1)
        let page = ModelProvidersViewController(context: context, store: store)
        page.isCurrent = { true }
        page.loadViewIfNeeded()
        await waitUntil { self.text(page, 0) == "当前提供商：a" }
        let model = store.model(for: context)
        model.refresh()
        await waitUntil { !model.loading }
        XCTAssertEqual(text(page, 0), ModelProvidersText.error("request_timeout"))
        XCTAssertFalse(try XCTUnwrap(cell(page, 1, 0)).accessibilityTraits.contains(.selected), "Only the last known state")
        XCTAssertTrue(try XCTUnwrap(cell(page, 1, 1)).accessibilityTraits.contains(.notEnabled))
        page.confirmed(Self.provider("b"))
        XCTAssertNil(model.switchingTo)
        model.refresh()
        await waitUntil { self.text(page, 0) == "当前提供商：a" }
        XCTAssertFalse(try XCTUnwrap(cell(page, 1, 1)).accessibilityTraits.contains(.notEnabled))
        let types = await host.commands.map(\.type)
        XCTAssertEqual(Set(types), ["host.providers.list"])
    }

    func testASwitchThatLostItsConnectionIsCheckedAfterReconnecting() async {
        let lost = Host { _, _ in throw TransportError.disconnected }
        let host = Host { command, count in
            Self.reply(command, "host.providers.list.result", Self.list(["a", "b"].map { Self.row($0, current: $0 == (count == 1 ? "a" : "b")) }))
        }
        let store = ModelProvidersStore(), binding = TestBindings.make()
        let old = store.model(for: RemoteContext(binding: binding, gateway: lost, generation: 1))
        old.switchTo(Self.provider("b"))
        await waitUntil { old.switchingTo == nil }
        let model = store.model(for: RemoteContext(binding: binding, gateway: host, generation: 2))
        model.refresh()
        await waitUntil { !model.loading }
        XCTAssertTrue(model.switchStatus?.contains("仍是「a」。电脑可能还在处理") == true, model.switchStatus ?? "")
        model.refresh()
        await waitUntil { !model.loading }
        XCTAssertNil(model.switchStatus, "Checked once")
        XCTAssertEqual(model.snapshot?.current?.id, "b")

        old.switchTo(Self.provider("b"))
        await waitUntil { old.switchingTo == nil }
        XCTAssertNil(store.model(for: RemoteContext(binding: TestBindings.make(), gateway: host, generation: 3)).unconfirmed, "Another target")
    }

    func testTheMenuOffersProvidersOnlyWhenTheComputerDoes() async throws {
        for offered in [true, false] {
            let connection = ScriptedConnection { command in
                command.type == "host.capabilities.get" && offered
                    ? RemoteEvent(requestId: command.requestID, eventType: "host.capabilities.result",
                                  payload: .object(["capabilities": .array([.string("authentication.providers.v1")])]))
                    : ScriptedConnection.standard(command)
            }
            let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [connection])
            let environment = harness.environment()
            addTeardownBlock { await environment.disconnect(); await harness.cleanup() }
            await environment.start()
            await waitUntil { environment.isReady }
            XCTAssertEqual(environment.offersModelProviders, offered)
            environment.disconnect()
            XCTAssertEqual(environment.offersModelProviders, offered, "Kept while the target reconnects")
        }
    }

    // MARK: Support

    private func text(_ page: ModelProvidersViewController, _ section: Int, _ row: Int = 0) -> String? {
        (cell(page, section, row)?.contentConfiguration as? UIListContentConfiguration)?.text
    }
    private func cell(_ page: ModelProvidersViewController, _ section: Int, _ row: Int) -> UITableViewCell? {
        page.tableView.dataSource?.tableView(page.tableView, cellForRowAt: IndexPath(row: row, section: section))
    }
    private func repository(_ answer: @escaping @Sendable (RemoteCommand) async throws -> RemoteEvent) -> ModelProvidersRepository {
        ModelProvidersRepository(gateway: Host { command, _ in try await answer(command) }, pause: {})
    }
    private static func provider(_ id: String, current: Bool = false) -> ModelProvider {
        ModelProvider(id: id, version: "v1", name: id, kind: "responses", model: "m", accountLabel: nil, current: current, changed: false, unavailableReason: nil)
    }
    private nonisolated static func row(_ id: String, _ extra: [String: JSONValue] = [:], current: Bool = false) -> JSONValue {
        .object(["id": .string(id), "version": .string("v1"), "name": .string(id), "kind": .string("responses"), "model": .string("m"),
                 "accountLabel": .null, "current": .bool(current), "changed": .bool(false), "unavailableReason": .null].merging(extra) { $1 })
    }
    private nonisolated static func list(_ rows: [JSONValue]) -> JSONValue { .object(["reconnectRequired": .bool(false), "providers": .array(rows)]) }
    private nonisolated static func reply(_ command: RemoteCommand, _ type: String, _ payload: JSONValue) -> RemoteEvent {
        RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: type, payload: payload)
    }

    private actor Host: RemoteGateway {
        private let answer: @Sendable (RemoteCommand, Int) async throws -> RemoteEvent
        private(set) var commands: [RemoteCommand] = []
        init(_ answer: @escaping @Sendable (RemoteCommand, Int) async throws -> RemoteEvent) { self.answer = answer }
        func request(_ command: RemoteCommand) async throws -> RemoteEvent {
            commands.append(command)
            return try await answer(command, commands.count)
        }
        func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    }
    private actor Gate {
        private var opened = false
        private var waiting: [CheckedContinuation<Void, Never>] = []
        func wait() async { if !opened { await withCheckedContinuation { waiting.append($0) } } }
        func open() { opened = true; waiting.forEach { $0.resume() }; waiting = [] }
    }
}
