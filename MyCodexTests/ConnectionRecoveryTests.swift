import Foundation
import XCTest
@testable import MyCodex

/// Automatic reconnection of the selected target: bounded, resettable backoff for transient
/// failures, no retry for trust, authorization or version failures, and no stale resumption.
@MainActor
final class ConnectionRecoveryTests: XCTestCase {
    func testTransientFailuresBackOffBoundedAndResetAfterSuccess() async throws {
        let failures = (0..<7).map { _ in ScriptedConnection(connectError: TransportError.network) as any ClientConnection }
        let recovered = ScriptedConnection(), later = ScriptedConnection()
        let delays = SleepRecorder()
        let (harness, environment) = try await make(connections: failures + [recovered, later], sleep: { await delays.record($0) })
        await environment.start()
        await waitUntil { environment.isReady }
        let firstRun = await delays.durations
        XCTAssertEqual(firstRun, [1, 2, 4, 8, 16, 30, 30].map { Duration.seconds($0) })
        XCTAssertEqual(harness.connections.count, 8, "Every attempt uses a fresh connection")

        // A later drop after a successful recovery starts again from the shortest delay.
        await recovered.publish(.failed(.network))
        await waitUntil { await later.connected.count == 1 }
        await waitUntil { environment.isReady }
        let secondRun = await delays.durations
        XCTAssertEqual(secondRun.count, 8)
        XCTAssertEqual(secondRun.last, .seconds(1))
    }

    func testJitterScalesDelayWithinBounds() async throws {
        let delays = SleepRecorder()
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [
            ScriptedConnection(connectError: TransportError.timeout), ScriptedConnection(connectError: TransportError.timeout), ScriptedConnection()])
        let environment = harness.environment(sleep: { await delays.record($0) }, jitter: { 5 })
        cleanUp(harness, environment)
        await environment.start()
        await waitUntil { environment.isReady }
        let recorded = await delays.durations
        XCTAssertEqual(recorded, [.milliseconds(1_200), .milliseconds(2_400)], "Jitter is clamped to 0.8...1.2")
    }

    func testCloudTransientRefusalsRetryButPermanentOnesWaitForTheUser() async throws {
        let transient: [TransportError] = [.cloud(409, "host_offline"), .cloud(409, "host_starting"), .cloud(503, "cloud_error"), .closed(1006), .timeout, .queueFull]
        for error in transient {
            let delays = SleepRecorder()
            let (_, environment) = try await make(connections: [ScriptedConnection(connectError: error), ScriptedConnection()], sleep: { await delays.record($0) })
            await environment.start()
            await waitUntil("\(error) must be retried") { environment.isReady }
            let recorded = await delays.durations
            XCTAssertEqual(recorded, [.seconds(1)], "\(error)")
        }
        let permanent: [(TransportError, String)] = [
            (.trustFailure, "身份验证失败"), (.cloud(403, "forbidden"), "未获授权"), (.cloud(426, "host_upgrade_required"), "请先更新该电脑上的 MyCodex"),
            (.cloud(409, "target_key_changed"), "电脑身份已变化"), (.cloud(401, "sign_in_required"), "登录信息无效"),
            (.identityMissing, "退出账号后重新登录"), (.closed(4001), "连接已关闭（4001）")]
        for (error, text) in permanent {
            let delays = SleepRecorder()
            let (harness, environment) = try await make(connections: [ScriptedConnection(connectError: error)], sleep: { await delays.record($0) })
            await environment.start()
            await waitUntil("\(error) message") { environment.stateText.contains(text) }
            for _ in 0..<20 { await Task.yield() }
            XCTAssertFalse(environment.isReady)
            XCTAssertFalse(environment.stateText.contains("正在等待重连"), "\(error)")
            let recorded = await delays.durations
            XCTAssertTrue(recorded.isEmpty, "\(error) must not be retried automatically")
            XCTAssertEqual(harness.connections.count, 1)
        }
    }

    func testExplicitDisconnectDuringBackoffCannotResumeOldAttempt() async throws {
        let gate = BackoffGate()
        let (harness, environment) = try await make(connections: [ScriptedConnection(connectError: TransportError.network), ScriptedConnection()],
                                                     sleep: { _ in await gate.wait() })
        await environment.start()
        await waitUntil { await gate.waiting }
        XCTAssertTrue(environment.stateText.contains("正在等待重连"))
        environment.disconnect()
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertFalse(environment.isReady)
        XCTAssertEqual(environment.stateText, "已断开")
        XCTAssertEqual(harness.connections.count, 1, "A cancelled backoff never opens another connection")
    }

    func testBackgroundDuringBackoffWaitsForForeground() async throws {
        let gate = BackoffGate()
        let (harness, environment) = try await make(connections: [ScriptedConnection(connectError: TransportError.network), ScriptedConnection()],
                                                     sleep: { _ in await gate.wait() })
        await environment.start()
        await waitUntil { await gate.waiting }
        environment.enterBackground()
        await gate.release()
        for _ in 0..<50 { await Task.yield() }
        XCTAssertEqual(harness.connections.count, 1)
        environment.enterForeground()
        await waitUntil { environment.isReady }
        XCTAssertEqual(harness.connections.count, 2)
    }

    private func make(connections: [any ClientConnection], sleep: @escaping @Sendable (Duration) async throws -> Void) async throws -> (EnvironmentHarness, AppEnvironment) {
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: connections)
        let environment = harness.environment(sleep: sleep)
        cleanUp(harness, environment)
        return (harness, environment)
    }

    private func cleanUp(_ harness: EnvironmentHarness, _ environment: AppEnvironment) {
        addTeardownBlock {
            await environment.disconnect()
            await harness.cleanup()
        }
    }
}

private actor BackoffGate {
    private var continuation: CheckedContinuation<Void, Never>?
    var waiting: Bool { continuation != nil }
    func wait() async { await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}
