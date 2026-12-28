import Foundation
import UserNotifications
import XCTest
@testable import MyCodex

/// Account observation, verified target switching with rollback, ended access and protected
/// writes, with a scripted Cloud endpoint and scripted target connections.
@MainActor
final class AppEnvironmentSwitchTests: XCTestCase {
    private func make(signedIn: Bool = true, bindingCount: Int = 0, connections: [any ClientConnection] = []) async throws -> (EnvironmentHarness, AppEnvironment) {
        let harness = try await EnvironmentHarness.make(signedIn: signedIn, bindingCount: bindingCount, connections: connections)
        let environment = harness.environment()
        cleanUp(harness, environment)
        return (harness, environment)
    }

    private func cleanUp(_ harness: EnvironmentHarness, _ environment: AppEnvironment) {
        addTeardownBlock {
            await environment.disconnect()
            await harness.cleanup()
        }
    }

    // MARK: Account

    func testStartSignedOutKeepsNoTargetAndMakesNoConnection() async throws {
        let (harness, environment) = try await make(signedIn: false, bindingCount: 2)
        await environment.start()
        XCTAssertTrue(environment.accountLoaded)
        XCTAssertFalse(environment.accountUnavailable)
        XCTAssertFalse(environment.signedIn)
        XCTAssertNil(environment.binding)
        XCTAssertTrue(environment.bindings.isEmpty)
        XCTAssertFalse(environment.isReady)
        XCTAssertEqual(environment.stateText, "请登录 MyCodex 账号")
        XCTAssertThrowsError(try environment.makeContext())
        let saved = try await harness.registry.snapshot()
        XCTAssertTrue(saved.bindings.isEmpty, "Targets of a signed-out device are dropped")
        XCTAssertEqual(harness.connections.count, 0)
    }

    func testStartSignedInRestoresSelectedOwnTargetAndConnects() async throws {
        let connection = ScriptedConnection()
        let (harness, environment) = try await make(bindingCount: 2, connections: [connection])
        let selected = try await harness.registry.snapshot().selectedBinding
        await environment.start()
        await waitUntil { environment.isReady }
        XCTAssertEqual(environment.account?.accountId, harness.account)
        XCTAssertEqual(environment.binding, selected)
        XCTAssertEqual(environment.bindings.count, 2)
        XCTAssertEqual(environment.stateText, "已连接")
        let connected = await connection.connected
        let types = await connection.commandTypes
        XCTAssertEqual(connected, [try XCTUnwrap(selected).id])
        XCTAssertEqual(types, ["host.capabilities.get", "interaction.pending.list"], "Reconnecting a saved target does not re-verify workspaces")
        let context = try environment.makeContext()
        XCTAssertTrue(environment.isCurrent(context))
    }

    func testLockedKeychainAtLaunchKeepsTargetsUntilRetry() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection()])
        let stored = harness.secrets.contents[DeviceRegistry.account]
        harness.secrets.locked = true
        await environment.start()
        XCTAssertTrue(environment.accountUnavailable)
        XCTAssertNil(environment.binding)
        XCTAssertEqual(environment.stateText, "暂时无法读取本机登录信息。")
        harness.secrets.locked = false
        XCTAssertEqual(harness.secrets.contents[DeviceRegistry.account], stored, "An unreadable account never drops saved targets")
        environment.retry()
        await waitUntil { environment.isReady }
        XCTAssertFalse(environment.accountUnavailable)
        XCTAssertEqual(environment.binding?.tenantId, harness.account)
        XCTAssertEqual(harness.secrets.contents[DeviceRegistry.account], stored)
    }

    func testAnotherAccountDropsOtherAccountTargetsAndDisconnects() async throws {
        let connection = ScriptedConnection()
        let (harness, environment) = try await make(bindingCount: 2, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady }
        let old = try environment.makeContext()
        let other = CloudSession(accountId: TestIDs.make(), deviceId: TestIDs.make(), accessToken: "other-token", identifier: "other@example.test")
        try await harness.cloud.sessions.save(other)
        await waitUntil { environment.account?.accountId == other.accountId }
        XCTAssertNil(environment.binding)
        XCTAssertTrue(environment.bindings.isEmpty)
        XCTAssertFalse(environment.isReady)
        XCTAssertFalse(environment.isCurrent(old))
        await waitUntil { environment.stateText == "请选择目标" }
        await waitUntil { await connection.disconnects > 0 }
        let saved = try await harness.registry.snapshot()
        XCTAssertTrue(saved.bindings.isEmpty)
        do { _ = try await old.gateway.request(RemoteCommand(type: "coding.sessions.list")); XCTFail("Old account context must be fenced") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }

        try await harness.cloud.sessions.clearIfCurrent(token: "other-token")
        await waitUntil { environment.account == nil }
        XCTAssertEqual(environment.stateText, "请登录 MyCodex 账号")
    }

    func testSameAccountIdentifierChangeKeepsConnection() async throws {
        let connection = ScriptedConnection()
        let (harness, environment) = try await make(bindingCount: 1, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady }
        let session = try XCTUnwrap(harness.session)
        try await harness.cloud.sessions.updateIdentifierIfCurrent(token: session.accessToken, identifier: "renamed@example.test")
        await waitUntil { environment.account?.identifier == "renamed@example.test" }
        XCTAssertTrue(environment.isReady)
        let disconnects = await connection.disconnects
        XCTAssertEqual(disconnects, 0)
    }

    func testRetiredV1TargetsAndTheirLocalFilesAreRemovedOnStart() async throws {
        let harness = try await EnvironmentHarness.make()
        let legacy = TestBindings.make().id
        try harness.secrets.write(PersistenceTests.legacyRegistry([legacy]), account: DeviceRegistry.legacyAccount)
        let draftFiles = MemoryDraftFiles(), navigationFiles = MemoryDraftFiles()
        let drafts = DraftStore(files: draftFiles), navigation = NavigationSelectionStore(files: navigationFiles)
        let key = DraftKey(bindingID: legacy, mode: "coding", sessionId: "v1-session")
        _ = try await drafts.edit(key, text: "v1 草稿", inputItems: [])
        _ = try await navigation.select(binding: legacy, mode: .coding, workspaceID: "w", sessionID: "v1-session")
        let environment = harness.environment(drafts: drafts, navigation: navigation)
        cleanUp(harness, environment)
        await environment.start()
        XCTAssertNil(harness.secrets.contents[DeviceRegistry.legacyAccount])
        XCTAssertNil(draftFiles.data(for: key))
        do { _ = try await drafts.load(key); XCTFail("Retired v1 scope stays fenced") }
        catch { XCTAssertEqual(error as? PersistenceError, .bindingNotFound) }
        do { _ = try await navigation.load(binding: legacy, mode: .coding); XCTFail() }
        catch { XCTAssertEqual(error as? PersistenceError, .bindingNotFound) }
    }

    // MARK: Target selection

    func testConnectToTargetPinsVerifiesWorkspacesThenCommits() async throws {
        let connection = ScriptedConnection()
        let (harness, environment) = try await make(connections: [connection])
        await environment.start()
        XCTAssertNil(environment.binding)
        XCTAssertEqual(environment.stateText, "请选择目标")
        let target = harness.cloud.target(name: "Windows")
        let failure = await environment.connect(to: target)
        XCTAssertNil(failure)
        XCTAssertTrue(environment.isReady)
        XCTAssertFalse(environment.switching)
        XCTAssertNil(environment.switchingTargetName)
        let binding = try XCTUnwrap(environment.binding)
        XCTAssertEqual(binding.id, BindingID(tenantId: harness.account, hostId: target.id, deviceId: harness.device))
        XCTAssertEqual(binding.displayName, "合成电脑 · Windows")
        let types = await connection.commandTypes
        XCTAssertEqual(types, ["coding.workspaces.list", "host.capabilities.get", "interaction.pending.list"])
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.selectedBinding, binding)
        XCTAssertEqual(environment.bindings, [binding])
        let computer = target.computerId
        await waitUntil { await harness.cloud.client.lastTarget(computer: computer) == target.id }

        // Choosing the connected target again is a no-op.
        let again = await environment.connect(to: target)
        XCTAssertNil(again)
        XCTAssertEqual(harness.connections.count, 1)
    }

    func testFailedVerificationRollsBackAndReconnectsOriginalTarget() async throws {
        let original = ScriptedConnection(), failing = ScriptedConnection(connectError: TransportError.network), restored = ScriptedConnection()
        // The switch is tried twice: the first attempt can meet a target that closed moments ago.
        let again = ScriptedConnection(connectError: TransportError.network)
        let (harness, environment) = try await make(bindingCount: 1, connections: [original, failing, again, restored])
        await environment.start()
        await waitUntil { environment.isReady }
        let previous = try XCTUnwrap(environment.binding)
        let target = harness.cloud.target(computerName: "合成电脑", name: "WSL")
        let failure = await environment.connect(to: target)
        XCTAssertEqual(failure, "无法连接 合成电脑 · WSL。请检查电脑是否在线、目标是否可用，以及手机的网络连接。如果电脑上的 MyCodex 已关闭，可重新选择目标来打开它。")
        XCTAssertEqual(environment.binding, previous)
        XCTAssertFalse(environment.switching)
        XCTAssertTrue(environment.stateText.hasPrefix("无法连接 合成电脑 · WSL。"))
        await waitUntil { environment.isReady }
        XCTAssertEqual(environment.binding, previous)
        let restoredBindings = await restored.connected
        XCTAssertEqual(restoredBindings, [previous.id])
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.selectedBinding, previous)
        XCTAssertFalse(saved.bindings.contains { $0.hostId == target.id }, "A target that failed verification is never committed")
        let originalDisconnects = await original.disconnects
        XCTAssertGreaterThan(originalDisconnects, 0)
    }

    func testCloudRefusalDuringSwitchUsesCloudMessage() async throws {
        let failing = ScriptedConnection(connectError: TransportError.cloud(409, "host_offline"))
        let (harness, environment) = try await make(connections: [failing])
        await environment.start()
        let target = harness.cloud.target(computerName: "合成电脑", name: "Windows")
        let failure = await environment.connect(to: target)
        XCTAssertEqual(failure, "无法连接 合成电脑 · Windows。电脑已离线，请在电脑上打开 MyCodex。如果希望以后从手机打开，请在电脑的“设备连接”中允许。")
        XCTAssertEqual(environment.stateText, "无法连接 合成电脑 · Windows。电脑已离线，请在电脑上打开 MyCodex。如果希望以后从手机打开，请在电脑的“设备连接”中允许。当前尚未选择目标。")
        XCTAssertNil(environment.binding)
        let saved = try await harness.registry.snapshot()
        XCTAssertTrue(saved.bindings.isEmpty)
    }

    func testWorkspaceReadFailureAfterSecureConnectionRollsBack() async throws {
        let original = ScriptedConnection(), restored = ScriptedConnection()
        let failing = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { throw TransportError.remote("workspace_unavailable") }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(bindingCount: 1, connections: [original, failing, restored])
        await environment.start()
        await waitUntil { environment.isReady }
        let previous = try XCTUnwrap(environment.binding)
        let target = harness.cloud.target(computerName: "合成电脑", name: "Windows")
        let result = await environment.connect(to: target)
        let failure = try XCTUnwrap(result)
        XCTAssertTrue(failure.hasPrefix("无法连接 合成电脑 · Windows。"))
        await waitUntil { environment.isReady }
        XCTAssertEqual(environment.binding, previous)
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.bindings, [previous])
        XCTAssertTrue(failure.contains("无法读取目标的工作区"), failure)
    }

    func testTargetSelectionRefusesKeyChangesUnsharedOldAndForeignTargets() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        await environment.start()
        let target = harness.cloud.target()
        let first = await environment.connect(to: target)
        XCTAssertNil(first)
        environment.disconnect()

        let changed = harness.cloud.target(id: target.id, computer: target.computerId)
        let keyChange = await environment.connect(to: changed)
        XCTAssertEqual(keyChange, CloudError(status: 409, code: "target_key_changed").userMessage)
        let unshared = await environment.connect(to: harness.cloud.target(grant: "revoked"))
        XCTAssertEqual(unshared, "当前目标已停止共享。")
        let old = await environment.connect(to: harness.cloud.target(protocolVersion: 1))
        XCTAssertEqual(old, "请先更新该电脑上的 MyCodex，再打开新版重试。")
        let foreign = TestBindings.make(device: harness.device)
        let refused = await environment.switchTo(foreign)
        XCTAssertEqual(refused, "当前目标不属于已登录的账号。")
        XCTAssertEqual(harness.connections.count, 1, "Refused targets never open a connection")
    }

    func testEndTargetAccessClearsSelectionButKeepsSavedTarget() async throws {
        let connection = ScriptedConnection()
        let (harness, environment) = try await make(bindingCount: 1, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady }
        let ended = try XCTUnwrap(environment.binding)
        let context = try environment.makeContext()
        await environment.endTargetAccess(message: "当前目标已停止共享。")
        XCTAssertNil(environment.binding)
        XCTAssertFalse(environment.isReady)
        XCTAssertFalse(environment.isCurrent(context))
        XCTAssertEqual(environment.stateText, "当前目标已停止共享。")
        XCTAssertThrowsError(try environment.makeContext())
        let saved = try await harness.registry.snapshot()
        XCTAssertNil(saved.selectedID)
        XCTAssertEqual(saved.bindings, [ended])
        XCTAssertEqual(environment.bindings, [ended])
        await waitUntil { await connection.disconnects > 0 }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertEqual(harness.connections.count, 1, "Ended access does not reconnect")
    }

    func testReconnectPicksUpARaisedBindingVersionAndRefusesChangedKeys() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection(), ScriptedConnection()])
        let keys = TestHostKeys()
        let saved = harness.binding(hostKeys: keys)
        try await harness.registry.saveVerified(saved)
        let target = harness.cloud.target(id: saved.hostId, keys: keys, bindingVersion: saved.bindingVersion + 1)
        let targets = LockedTargets(target)
        harness.cloud.http.respond { request, _ in
            guard request.url?.path == "/v2/targets" else { return (404, Data()) }
            return ScriptedCloudHTTP.json(.object(["targets": .array([targets.value.json])]))
        }
        await environment.start()
        await waitUntil { environment.isReady }
        XCTAssertEqual(environment.binding?.bindingVersion, saved.bindingVersion + 1, "Re-approval raised the version; the reconnect carries it")
        let stored = try await harness.registry.snapshot()
        XCTAssertEqual(stored.selectedBinding?.bindingVersion, saved.bindingVersion + 1)

        // Keys that changed without the user choosing the target again are refused, never re-pinned.
        targets.value = harness.cloud.target(id: saved.hostId, keys: TestHostKeys(), bindingVersion: saved.bindingVersion + 1)
        environment.retry()
        await waitUntil { environment.stateText.contains("电脑身份已变化") }
        XCTAssertFalse(environment.isReady)
    }

    func testExplicitDisconnectKeepsTrustAndRetryReconnects() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        environment.disconnect()
        XCTAssertFalse(environment.isReady)
        XCTAssertEqual(environment.stateText, "已断开")
        XCTAssertEqual(environment.bindings.count, 1, "Disconnect never removes trust")
        let saved = try await harness.registry.snapshot()
        XCTAssertNotNil(saved.selectedID)
        environment.retry()
        await waitUntil { environment.isReady }
        XCTAssertEqual(harness.connections.count, 2)
    }

    // MARK: Protected writes

    func testProtectedWritesKeepDurableV2OperationIDAcrossFailedRetry() async throws {
        let attempts = AttemptCounter()
        let connection = ScriptedConnection { command in
            if command.type == "coding.session.create", await attempts.next() == 1 { throw TransportError.network }
            return ScriptedConnection.standard(command)
        }
        let (_, environment) = try await make(bindingCount: 1, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady }
        let context = try environment.makeContext()
        let create = RemoteCommand(type: "coding.session.create", payload: .object(["workspaceId": .string("w"), "title": .string("合成")]))
        do { _ = try await context.gateway.request(create); XCTFail("The first attempt fails in transit") }
        catch { XCTAssertEqual(error as? TransportError, .network) }
        let retried = RemoteCommand(type: "coding.session.create", payload: .object(["title": .string("合成"), "workspaceId": .string("w")]))
        let response = try await context.gateway.request(retried)
        _ = try await context.gateway.request(create)
        _ = try await context.gateway.request(RemoteCommand(type: "coding.sessions.list", payload: .object(["workspaceId": .string("w")])))
        _ = try await context.gateway.request(RemoteCommand(type: "coding.message.send", payload: .object(["text": .string("x")]),
                                                            operationID: "v2.1800000000.0123456789abcdef0123456789abcdef"))

        let commands = await connection.commands
        let sent = commands.filter { !["host.capabilities.get", "interaction.pending.list"].contains($0.type) }
        XCTAssertEqual(sent.map(\.type), ["coding.session.create", "coding.session.create", "coding.session.create", "coding.sessions.list", "coding.message.send"])
        let first = try XCTUnwrap(sent[0].operationID)
        XCTAssertTrue(OperationID.isValid(first), first)
        XCTAssertEqual(sent[1].operationID, first, "A retry after a failed request reuses the operation ID")
        XCTAssertEqual(response.operationId, first)
        XCTAssertNotNil(sent[2].operationID)
        XCTAssertNotEqual(sent[2].operationID, first, "An answered write retires its ID")
        XCTAssertNil(sent[3].operationID, "Reads carry no operation ID")
        XCTAssertEqual(sent[4].operationID, "v2.1800000000.0123456789abcdef0123456789abcdef", "A caller-supplied ID is kept")
        XCTAssertEqual(sent[1].requestID, retried.requestID, "Each attempt keeps its own request ID")
    }

    func testInteractionAnswersCarryDurableOperationIDs() async throws {
        let approval: JSONValue = .object(["eventType": .string("approval.requested"), "payload": .object([
            "requestId": .string("approval-1"), "questionText": .string("允许运行合成检查？"),
            "decisions": .array([.object(["id": .string("allow_once"), "label": .string("允许一次")])])])])
        let attempts = AttemptCounter()
        let connection = ScriptedConnection { command in
            switch command.type {
            case "interaction.pending.list":
                return RemoteEvent(requestId: command.requestID, eventType: "interaction.pending.list.result", payload: .object(["events": .array([approval])]))
            case "approval.respond":
                if await attempts.next() == 1 { throw TransportError.network }
                return RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: "approval.respond.result")
            default: return ScriptedConnection.standard(command)
            }
        }
        let (_, environment) = try await make(bindingCount: 1, connections: [connection])
        await environment.start()
        await waitUntil { environment.isReady }
        let store = try XCTUnwrap(environment.makeContext().interactionStore)
        let key = InteractionKey(kind: .approval, requestID: "approval-1")
        await waitUntil { store.request(key) != nil }
        await store.respond(key, choice: "allow_once")
        // The first answer was lost in transit; answering again must reuse the same operation.
        await store.refresh()
        await waitUntil { store.canRespond(key) }
        await store.respond(key, choice: "allow_once")
        let answers = await connection.commands.filter { $0.type == "approval.respond" }
        XCTAssertGreaterThanOrEqual(answers.count, 2)
        let first = try XCTUnwrap(answers[0].operationID, "Approval answers are protected writes")
        XCTAssertTrue(OperationID.isValid(first), first)
        XCTAssertEqual(answers[1].operationID, first, "A retried answer keeps its operation ID")
    }

    func testFailedRetryOfTheCurrentTargetDoesNotClaimToRestoreIt() async throws {
        let failing = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { throw TransportError.remote("internal_error") }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(connections: [ScriptedConnection(), failing, ScriptedConnection()])
        await environment.start()
        let target = harness.cloud.target(computerName: "合成电脑", name: "Windows")
        let selected = await environment.connect(to: target)
        XCTAssertNil(selected)
        let current = try XCTUnwrap(environment.binding)
        let failure = await environment.switchTo(current)
        XCTAssertNotNil(failure)
        XCTAssertTrue(environment.stateText.contains("当前目标「合成电脑 · Windows」未连接。"), environment.stateText)
        XCTAssertFalse(environment.stateText.contains("正在恢复"), environment.stateText)
        XCTAssertEqual(environment.binding?.id, current.id)
    }

    // MARK: Opening MyCodex on the computer

    func testOnlyOpeningTheAppAndChoosingATargetMayWakeTheComputer() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [
            ScriptedConnection(connectError: TransportError.trustFailure), ScriptedConnection(connectError: TransportError.trustFailure),
            ScriptedConnection(connectError: TransportError.trustFailure), ScriptedConnection()])
        let wake = harness.cloud.client.wake
        await environment.start()
        let host = try XCTUnwrap(environment.binding).hostId
        XCTAssertTrue(wake.allows(host), "Opening the app")
        await waitUntil { harness.connections.count == 1 }
        environment.enterBackground()
        XCTAssertFalse(wake.allows(host))
        environment.enterForeground()
        await waitUntil { wake.allows(host) && harness.connections.count == 2 }

        // A tapped reminder may be about another computer.
        environment.withdrawWake()
        XCTAssertFalse(wake.allows(host))
        environment.retry()
        await waitUntil { harness.connections.count == 3 }
        XCTAssertFalse(wake.allows(host), "Reconnecting is not something the user did")

        let target = harness.cloud.target()
        let failure = await environment.connect(to: target)
        XCTAssertNil(failure)
        XCTAssertFalse(wake.allows(target.id), "Used up by the secure connection")
    }

    func testAReminderThatOpensTheAppLeavesTheCurrentTargetClosed() async throws {
        for tappedFirst in [true, false] {
            let refused = { ScriptedConnection(connectError: TransportError.trustFailure) }
            let (harness, environment) = try await make(bindingCount: 1, connections: [refused(), refused(), refused()])
            let wake = harness.cloud.client.wake, push = PushNotifications(system: SilentPush())
            if tappedFirst { push.handle(.invitation(requestId: "r")); push.attach(environment) }
            else { push.attach(environment); push.handle(.invitation(requestId: "r")) }
            await environment.start()
            let host = try XCTUnwrap(environment.binding).hostId
            XCTAssertFalse(wake.allows(host))
            await waitUntil { harness.connections.count == 1 }

            // Tapped in the background, before the app is told that it comes back.
            var opened = 0
            push.open = { _ in opened += 1; return true }
            push.deliverPending()
            XCTAssertEqual(opened, 1)
            environment.enterBackground()
            push.handle(.invitation(requestId: "r"))
            XCTAssertEqual(opened, 1, "Nothing opens in the background")
            environment.enterForeground()
            push.deliverPending()
            XCTAssertEqual(opened, 2)
            await waitUntil { harness.connections.count == 2 }
            XCTAssertFalse(wake.allows(host))
            environment.enterBackground()
            environment.enterForeground()
            await waitUntil { harness.connections.count == 3 }
            XCTAssertTrue(wake.allows(host), "Coming back without a reminder")
        }
    }

    func testASwitchTriesATargetThatJustClosedOnceMore() async throws {
        let first = ScriptedConnection(connectError: TransportError.timeout), second = ScriptedConnection()
        let harness = try await EnvironmentHarness.make(connections: [first, second])
        let sleeps = SleepRecorder()
        let environment = harness.environment(sleep: { await sleeps.record($0) })
        cleanUp(harness, environment)
        await environment.start()
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        XCTAssertTrue(environment.isReady)
        XCTAssertEqual(harness.connections.count, 2)
        let durations = await sleeps.durations
        XCTAssertEqual(durations, [.seconds(2)])
    }

    func testWaitingForTheComputerIsShownUntilTheConnectionGoesOn() async throws {
        let hanging = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { try await Task.sleep(for: .seconds(2)) }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(connections: [hanging])
        await environment.start()
        let target = harness.cloud.target(computerName: "合成电脑", name: "Windows")
        let switching = Task { await environment.connect(to: target) }
        await waitUntil { environment.stateText.hasPrefix("已建立安全连接") }
        let wake = harness.cloud.client.wake, other = TestIDs.make()
        wake.allow(other)
        wake.report(try XCTUnwrap(wake.current(for: other)), waiting: true)
        wake.allow(target.id)
        let permit = try XCTUnwrap(wake.current(for: target.id))
        wake.report(permit, waiting: true)
        await waitUntil { environment.stateText == AppEnvironment.wakingText }
        XCTAssertNotNil(WorkRootHint.text(hasTarget: true, ready: false, switching: true, stateText: environment.stateText))
        wake.report(permit, waiting: false)
        await waitUntil { environment.stateText == "正在连接 合成电脑 · Windows…" }
        environment.cancelSwitch()
        _ = await switching.value
    }

    func testCancellingBeforeTheConnectionEndsThePermission() async throws {
        let harness = try await EnvironmentHarness.make(connections: [ScriptedConnection(connectError: TransportError.timeout)])
        let environment = harness.environment(sleep: { _ in try await Task.sleep(for: .seconds(30)) })
        cleanUp(harness, environment)
        await environment.start()
        let target = harness.cloud.target()
        let switching = Task { await environment.connect(to: target) }
        await waitUntil { harness.connections.count == 1 }
        XCTAssertTrue(harness.cloud.client.wake.allows(target.id), "Not connected yet")
        environment.cancelSwitch()
        XCTAssertFalse(harness.cloud.client.wake.allows(target.id), "A cancelled switch must not open the target later")
        _ = await switching.value   // Ends at once, not after the pause before the second attempt.
        XCTAssertEqual(harness.connections.count, 1)
    }

    func testAnOutdatedReconnectNeverReplacesTheChosenTargetsConnection() async throws {
        let chosen = ScriptedConnection()
        let (harness, environment) = try await make(bindingCount: 1, connections: [chosen])
        let released = LockedFlag(), entered = LockedFlag()
        harness.cloud.http.respond { request, _ in
            if request.url?.path == "/v2/targets" {
                entered.set()
                // Not cancellable, like an answer that was already on its way.
                while !released.value { await Task.yield() }
            }
            return (404, Data())
        }
        await environment.start()
        await waitUntil("The saved target's reconnect reads the directory") { entered.value }
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        released.set()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(harness.connections.count, 1)
        _ = try await environment.makeContext().gateway.request(RemoteCommand(type: "coding.workspaces.list"))
        let types = await chosen.commandTypes
        XCTAssertEqual(types.filter { $0 == "coding.workspaces.list" }.count, 2, "Pages use the chosen target's connection")
    }

    func testATargetChosenJustBeforeBackgroundingIsNotOpenedFromThere() async throws {
        let (harness, environment) = try await make(connections: [ScriptedConnection()])
        await environment.start()
        let gate = DispatchSemaphore(value: 0), entered = LockedFlag()
        harness.secrets.writeHook = { account in
            guard account == CloudClient.pinAccount else { return }
            entered.set(); gate.wait()
        }
        let target = harness.cloud.target()
        let switching = Task { await environment.connect(to: target) }
        await waitUntil { entered.value }
        environment.enterBackground()
        harness.secrets.writeHook = nil
        gate.signal()
        let result = await switching.value
        XCTAssertEqual(result, "已取消切换。")
        XCTAssertFalse(harness.cloud.client.wake.allows(target.id))
        XCTAssertEqual(harness.connections.count, 0)
    }

    func testNothingShowsThePreviousTargetsStateForTheNewOne() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        var shown: [String] = []
        let observer = NotificationCenter.default.addObserver(forName: .environmentChanged, object: environment, queue: nil) { _ in
            MainActor.assumeIsolated { if environment.switching { shown.append(environment.stateText) } }
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        _ = await environment.connect(to: harness.cloud.target(computerName: "合成电脑", name: "WSL"))
        XCTAssertEqual(shown.first, "正在连接 合成电脑 · WSL…")
    }

    private struct SilentPush: PushSystem {
        func authorizationStatus() async -> UNAuthorizationStatus { .denied }
        func requestAuthorization() async throws -> Bool { false }
        func registerForRemoteNotifications() {}
        func unregisterForRemoteNotifications() {}
        func removeDeliveredNotifications() {}
    }

    func testCancellingASwitchReconnectsThePreviousTarget() async throws {
        let hanging = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { try await Task.sleep(for: .seconds(2)) }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), hanging, ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let previous = try XCTUnwrap(environment.binding)
        let switching = Task { await environment.connect(to: harness.cloud.target(computerName: "合成电脑", name: "WSL")) }
        await waitUntil { environment.switching }
        environment.cancelSwitch()
        XCTAssertFalse(environment.switching)
        XCTAssertEqual(environment.binding?.id, previous.id)
        XCTAssertTrue(environment.stateText.hasPrefix("已取消切换。"), environment.stateText)
        let result = await switching.value
        XCTAssertEqual(result, "已取消切换。")
        await waitUntil { environment.isReady }
        XCTAssertEqual(environment.binding?.id, previous.id)
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.selectedID, previous.id, "A cancelled switch commits nothing")
    }

    func testAnUncommittedTargetIsNotCurrentAndBackgroundingReturnsToThePreviousTarget() async throws {
        let hanging = ScriptedConnection { command in
            if command.type == "coding.workspaces.list" { try await Task.sleep(for: .seconds(2)) }
            return ScriptedConnection.standard(command)
        }
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), hanging, ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let previous = try XCTUnwrap(environment.binding)
        let old = try environment.makeContext()
        let switching = Task { await environment.connect(to: harness.cloud.target(computerName: "合成电脑", name: "WSL")) }
        await waitUntil { environment.switching }
        XCTAssertEqual(environment.committedBinding?.id, previous.id, "The committed target is still the previous one")
        XCTAssertThrowsError(try environment.makeContext(), "Pages get no context for a target being verified")
        XCTAssertFalse(environment.isCurrent(old))
        environment.enterBackground()
        XCTAssertFalse(environment.switching)
        XCTAssertEqual(environment.binding?.id, previous.id, "An unverified switch ends with the previous target")
        _ = await switching.value
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.selectedID, previous.id)
    }

    func testATargetSavedJustBeforeBackgroundingStaysChosen() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let gate = DispatchSemaphore(value: 0)
        let entered = LockedFlag()
        harness.secrets.writeHook = { account in
            guard account == DeviceRegistry.account else { return }
            entered.set(); gate.wait()
        }
        let target = harness.cloud.target(computerName: "合成电脑", name: "WSL")
        let switching = Task { await environment.connect(to: target) }
        await waitUntil { entered.value }
        XCTAssertFalse(environment.canCancelSwitch, "A switch being saved can no longer be cancelled")
        environment.cancelSwitch()
        XCTAssertTrue(environment.switching, "Cancelling during the save is refused")
        environment.enterBackground()
        harness.secrets.writeHook = nil
        gate.signal()
        let result = await switching.value
        XCTAssertNil(result, "The saved choice is reported as chosen, not cancelled")
        XCTAssertEqual(environment.binding?.hostId, target.id)
        let saved = try await harness.registry.snapshot()
        XCTAssertEqual(saved.selectedBinding?.hostId, target.id, "Memory and storage agree")
    }

    func testOldContextCannotWriteAfterTargetChange() async throws {
        let (harness, environment) = try await make(bindingCount: 1, connections: [ScriptedConnection(), ScriptedConnection()])
        await environment.start()
        await waitUntil { environment.isReady }
        let old = try environment.makeContext()
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertNil(failure)
        XCTAssertFalse(environment.isCurrent(old))
        do { _ = try await old.gateway.request(RemoteCommand(type: "coding.message.send", payload: .object(["text": .string("迟到")]))); XCTFail() }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        let oldEvents = await old.gateway.events()
        var delivered = 0
        for await _ in oldEvents { delivered += 1 }
        XCTAssertEqual(delivered, 0, "An old context's event stream ends immediately")
    }
}

private actor AttemptCounter {
    private var value = 0
    func next() -> Int { value += 1; return value }
}


final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}


/// A Cloud target the scripted HTTP handler serves; tests swap it mid-run.
final class LockedTargets: @unchecked Sendable {
    private let lock = NSLock()
    private var target: CloudTarget
    init(_ target: CloudTarget) { self.target = target }
    var value: CloudTarget {
        get { lock.withLock { target } }
        set { lock.withLock { target = newValue } }
    }
}

extension CloudTarget {
    /// The `/v2/targets` row for this target.
    var json: JSONValue {
        .object(["id": .string(id), "hostDeviceId": .string(computerId), "computerName": .string(computer), "name": .string(name),
                 "grant": .string(grant), "signingKey": .string(signingKey), "agreementKey": .string(agreementKey),
                 "protocolVersion": .int(Int64(protocolVersion)), "bindingVersion": .int(bindingVersion)])
    }
}
