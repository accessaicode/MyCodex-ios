import Foundation
import XCTest
@testable import MyCodex

@MainActor
final class PersistenceEnvironmentTests: XCTestCase {
    func testRetryAfterLockedLaunchReloadsRetainedBinding() async throws {
        let connection = FixtureConnection()
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [connection])
        defer { harness.cleanup() }
        let selected = try await harness.registry.snapshot().selectedBinding
        let binding = try XCTUnwrap(selected)
        let originalTrust = try harness.secrets.read(account: DeviceRegistry.account)
        harness.secrets.locked = true
        let environment = harness.environment()
        await environment.start()
        XCTAssertNil(environment.binding)
        XCTAssertFalse(environment.isReady)
        XCTAssertTrue(environment.accountUnavailable)
        harness.secrets.locked = false
        environment.retry()
        await eventually { environment.isReady }
        XCTAssertEqual(environment.binding?.id, binding.id)
        XCTAssertEqual(try harness.secrets.read(account: DeviceRegistry.account), originalTrust)
        environment.disconnect()
    }

    func testConnectionBecomesWritableOnlyAfterRecoverySnapshots() async throws {
        let fixture = FixtureConnection(holdRecovery: true)
        let environment = try await makeEnvironment(connections: [fixture])
        await environment.start()
        await eventually { await fixture.requestTypes.contains("interaction.pending.list") }
        XCTAssertFalse(environment.isReady)
        XCTAssertThrowsError(try environment.makeContext())
        await fixture.completeRecovery()
        await eventually { environment.isReady }
        XCTAssertTrue(environment.isReady)
        let types = await fixture.requestTypes
        XCTAssertEqual(types, ["host.capabilities.get", "interaction.pending.list"])
    }

    func testFeedbackIsGlobalDeduplicatedAndRejectsBackgroundOrOldConnectionEvents() async throws {
        let first = FixtureConnection(holdRecovery: true)
        let second = FixtureConnection()
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [first, second])
        defer { harness.cleanup() }
        var cues: [LocalFeedbackCue] = []
        let preferences = LocalPreferences(defaults: harness.defaults, playSound: { cues.append($0) }, playHaptic: {})
        let environment = harness.environment(preferences: preferences)
        await environment.start()
        await eventually { await first.requestTypes.contains("interaction.pending.list") }
        let event = RemoteEvent(eventType: "coding.message.completed", payload: .object(["turnId": .string("synthetic-turn")]))
        await first.emit(event)
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(cues.isEmpty, "Recovery is not ready for user feedback")
        await first.completeRecovery()
        await eventually { environment.isReady }
        await first.emit(event)
        await first.emit(event)
        await eventually { cues.count == 1 }
        environment.enterBackground()
        await first.emit(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("old-request")])) )
        environment.enterForeground()
        await eventually { environment.isReady }
        await first.emit(event)
        await second.emit(event)
        await eventually { cues.count == 2 }
        XCTAssertEqual(cues, [.turnCompleted, .turnCompleted])
        environment.disconnect()
    }

    func testOldContextNeverRoutesToNewHostAndRejectsLateResponses() async throws {
        let first = FixtureConnection()
        let second = FixtureConnection()
        let environment = try await makeEnvironment(connections: [first, second], bindingCount: 2)
        await environment.start()
        await eventually { environment.isReady }
        let old = try environment.makeContext()
        let inFlight = Task { try await old.gateway.request(RemoteCommand(type: "synthetic.delayed")) }
        await eventually { await first.hasDelayedRequest }
        let target = try XCTUnwrap(environment.bindings.first(where: { $0.id != old.binding.id }))
        let failure = await environment.switchTo(target)
        XCTAssertNil(failure)
        XCTAssertTrue(environment.isReady)
        XCTAssertFalse(environment.isCurrent(old))
        do { _ = try await old.gateway.request(RemoteCommand(type: "synthetic.write")); XCTFail() }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        await first.completeDelayed()
        do { _ = try await inFlight.value; XCTFail("Late response must not reach new context") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        let secondTypes = await second.requestTypes
        XCTAssertFalse(secondTypes.contains("synthetic.write"))
        XCTAssertFalse(secondTypes.contains("synthetic.delayed"))
    }

    func testDeferredRetryAndForegroundCannotOverrideNewExplicitSelection() async throws {
        for foreground in [false, true] {
            // Spare connections: a deferred restart may begin its own attempt before the switch supersedes it.
            let environment = try await makeEnvironment(connections: (0..<4).map { _ in FixtureConnection() }, bindingCount: 2)
            await environment.start()
            await eventually { environment.isReady }
            let target = try XCTUnwrap(environment.bindings.first { $0.id != environment.binding?.id })
            if foreground { environment.enterBackground(); environment.enterForeground() }
            else { environment.retry() }
            let failure = await environment.switchTo(target)
            XCTAssertNil(failure)
            await eventually { environment.isReady }
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(environment.binding?.id, target.id)
            environment.disconnect()
        }
    }

    func testBackgroundInvalidatesContextWithoutStoppingHostTask() async throws {
        let first = FixtureConnection()
        let second = FixtureConnection()
        let environment = try await makeEnvironment(connections: [first, second])
        await environment.start()
        await eventually { environment.isReady }
        let old = try environment.makeContext()
        environment.enterBackground()
        XCTAssertFalse(environment.isReady)
        XCTAssertFalse(environment.isCurrent(old))
        await eventually { await first.disconnects > 0 }
        let types = await first.requestTypes
        XCTAssertFalse(types.contains { $0.contains("stop") })
        environment.enterForeground()
        await eventually { environment.isReady }
        let resumed = try environment.makeContext()
        XCTAssertNotEqual(resumed.generation, old.generation)
        let secondTypes = await second.requestTypes
        XCTAssertEqual(secondTypes, ["host.capabilities.get", "interaction.pending.list"])
    }

    func testTrustFailureDoesNotAutomaticallyRetry() async throws {
        let fixture = FixtureConnection(connectError: .trustFailure)
        let sleeps = SleepCounter()
        let environment = try await makeEnvironment(connections: [fixture], sleep: { _ in await sleeps.increment() })
        await environment.start()
        await eventually { environment.stateText.contains("身份验证失败") }
        XCTAssertFalse(environment.isReady)
        let count = await sleeps.count
        XCTAssertEqual(count, 0)
    }

    func testTransientFailureRetriesWithFreshConnectionAndRecovery() async throws {
        let first = FixtureConnection(connectError: .network)
        let second = FixtureConnection()
        let sleeps = SleepCounter()
        let environment = try await makeEnvironment(connections: [first, second], sleep: { duration in
            await sleeps.increment(duration)
        })
        await environment.start()
        await eventually { environment.isReady }
        XCTAssertTrue(environment.isReady)
        let firstConnects = await first.connects
        let secondConnects = await second.connects
        let delays = await sleeps.durations
        XCTAssertEqual(firstConnects, 1)
        XCTAssertEqual(secondConnects, 1)
        XCTAssertEqual(delays, [.seconds(1)])
    }

    func testExplicitDisconnectDoesNotReconnectOnForeground() async throws {
        let first = FixtureConnection()
        let second = FixtureConnection()
        let environment = try await makeEnvironment(connections: [first, second])
        await environment.start()
        await eventually { environment.isReady }
        environment.disconnect()
        environment.enterBackground()
        environment.enterForeground()
        for _ in 0..<10 { await Task.yield() }
        XCTAssertFalse(environment.isReady)
        let connects = await second.connects
        XCTAssertEqual(connects, 0)
    }

    func testMalformedRecoveryDoesNotMakeConnectionWritable() async throws {
        let fixture = FixtureConnection(malformedRecovery: true)
        let environment = try await makeEnvironment(connections: [fixture])
        await environment.start()
        await eventually { environment.stateText.contains("格式无法验证") }
        XCTAssertFalse(environment.isReady)
        XCTAssertThrowsError(try environment.makeContext())
    }

    func testFailureDuringRecoveryInvalidatesLateSuccess() async throws {
        let fixture = FixtureConnection(failAfterRecovery: true)
        let environment = try await makeEnvironment(connections: [fixture])
        await environment.start()
        await eventually { environment.stateText.contains("身份验证失败") }
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(environment.isReady)
        XCTAssertThrowsError(try environment.makeContext())
    }

    private func eventually(_ condition: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Condition did not become true", file: file, line: line)
    }

    private func makeEnvironment(connections: [FixtureConnection], bindingCount: Int = 1,
                                 sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }) async throws -> AppEnvironment {
        let harness = try await EnvironmentHarness.make(bindingCount: bindingCount, connections: connections)
        let environment = harness.environment(sleep: sleep)
        addTeardownBlock {
            await environment.disconnect()
            await harness.cleanup()
        }
        return environment
    }
}

private actor SleepCounter {
    var count = 0
    var durations: [Duration] = []
    func increment(_ duration: Duration = .zero) { count += 1; durations.append(duration) }
}

private actor FixtureConnection: ClientConnection {
    private let connectError: TransportError?
    private let holdRecovery: Bool
    private let malformedRecovery: Bool
    private let failAfterRecovery: Bool
    private var stateContinuation: AsyncStream<ConnectionState>.Continuation?
    private var eventContinuations: [AsyncStream<RemoteEvent>.Continuation] = []
    private var recovery: CheckedContinuation<RemoteEvent, any Error>?
    private var delayed: CheckedContinuation<RemoteEvent, any Error>?
    private(set) var requestTypes: [String] = []
    private(set) var connects = 0
    private(set) var disconnects = 0
    var hasDelayedRequest: Bool { delayed != nil }

    init(holdRecovery: Bool = false, connectError: TransportError? = nil,
         malformedRecovery: Bool = false, failAfterRecovery: Bool = false) {
        self.holdRecovery = holdRecovery; self.connectError = connectError
        self.malformedRecovery = malformedRecovery; self.failAfterRecovery = failAfterRecovery
    }
    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws {
        connects += 1
        if let connectError { throw connectError }
        stateContinuation?.yield(.ready)
    }
    func disconnect() {
        disconnects += 1
        stateContinuation?.finish()
        eventContinuations.forEach { $0.finish() }
        eventContinuations.removeAll()
    }
    func states() -> AsyncStream<ConnectionState> {
        AsyncStream { stateContinuation = $0 }
    }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { eventContinuations.append($0) } }
    func emit(_ event: RemoteEvent) { eventContinuations.forEach { $0.yield(event) } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        requestTypes.append(command.type)
        if holdRecovery, command.type == "interaction.pending.list" {
            return try await withCheckedThrowingContinuation { recovery = $0 }
        }
        if command.type == "synthetic.delayed" {
            return try await withCheckedThrowingContinuation { delayed = $0 }
        }
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([])]))
        }
        if command.type == "interaction.pending.list" {
            if malformedRecovery { return RemoteEvent(eventType: "synthetic.result") }
            if failAfterRecovery {
                stateContinuation?.yield(.failed(.trustFailure))
                try await Task.sleep(for: .milliseconds(20))
            }
            return RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array([])]))
        }
        return RemoteEvent(eventType: "synthetic.result")
    }
    func completeRecovery() {
        recovery?.resume(returning: RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array([])]))); recovery = nil
    }
    func completeDelayed() {
        delayed?.resume(returning: RemoteEvent(eventType: "synthetic.result")); delayed = nil
    }
}
