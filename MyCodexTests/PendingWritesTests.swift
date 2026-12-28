import Foundation
import XCTest
@testable import MyCodex

final class PendingRemoteWritesTests: XCTestCase {
    private func required(_ writes: PendingRemoteWrites, _ binding: BindingID, _ command: RemoteCommand,
                          file: StaticString = #filePath, line: UInt = #line) async throws -> PendingRemoteWrites.Pending {
        let pending = await writes.prepare(binding: binding, command: command)
        return try XCTUnwrap(pending, "A protected write needs an operation ID", file: file, line: line)
    }

    private func makeSuite() -> String {
        let suite = "com.mycodex.mobile.tests.pending." + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return suite
    }

    func testOperationIDFormat() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let id = OperationID.make(now: now)
        let parts = id.split(separator: ".").map(String.init)
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts[0], "v2")
        XCTAssertEqual(parts[1], "1800000000")
        XCTAssertEqual(parts[2].count, 32)
        XCTAssertTrue(OperationID.isValid(id))
        XCTAssertNotEqual(OperationID.make(now: now), id, "Every call is unique")
        let hex = "0123456789abcdef0123456789abcdef"
        XCTAssertTrue(OperationID.isValid("v2.1." + hex))
        for invalid in ["v1.1800000000." + hex, "v2.0." + hex, "v2.-5." + hex, "v2.01800000000." + hex, "v2.+1800000000." + hex,
                        "v2.1800000000." + hex.uppercased(), "v2.1800000000." + hex.dropLast(), "v2.1800000000." + hex + "0",
                        "v2.1800000000." + hex + ".extra", "v2..", "", UUID().uuidString.lowercased(),
                        "v2.1800000000." + String(repeating: "g", count: 32)] {
            XCTAssertFalse(OperationID.isValid(invalid), invalid)
        }
    }

    func testSameActionReusesIDAcrossInstancesUntilAnswered() async throws {
        let suite = makeSuite()
        let clock = TestClock(1_800_000_000)
        let writes = PendingRemoteWrites(suite: suite, now: { clock.date })
        let binding = TestBindings.make().id
        let send = RemoteCommand(type: "coding.message.send", payload: .object(["sessionId": .string("s"), "text": .string("合成"), "n": .int(1)]))
        let first = try await required(writes, binding, send)
        XCTAssertTrue(OperationID.isValid(first.operation))
        XCTAssertTrue(first.operation.hasPrefix("v2.1800000000."))

        // Same target, type and payload (key order does not matter), even after a restart.
        let reordered = RemoteCommand(type: "coding.message.send", payload: .object(["n": .int(1), "text": .string("合成"), "sessionId": .string("s")]))
        let restarted = PendingRemoteWrites(suite: suite, now: { clock.date })
        let retried = try await required(restarted, binding, reordered)
        XCTAssertEqual(retried, first)

        let otherPayload = RemoteCommand(type: "coding.message.send", payload: .object(["sessionId": .string("s"), "text": .string("另一条"), "n": .int(1)]))
        let otherType = RemoteCommand(type: "office.message.send", payload: send.payload)
        let distinct = [try await required(writes, binding, otherPayload),
                        try await required(writes, TestBindings.make().id, send),
                        try await required(writes, binding, otherType)]
        XCTAssertFalse(distinct.contains { $0.operation == first.operation })
        XCTAssertEqual(Set(distinct.map(\.operation)).count, 3)
    }

    func testOnlyProtectedCommandsGetOperationIDs() async throws {
        let writes = PendingRemoteWrites(suite: makeSuite())
        let binding = TestBindings.make().id
        for type in ["coding.message.send", "office.message.send", "coding.session.create", "office.session.create", "approval.respond",
                     "tool.input.respond", "tool.input.cancel", "plan.execution.respond"] {
            let pending = await writes.prepare(binding: binding, command: RemoteCommand(type: type))
            XCTAssertNotNil(pending, type)
        }
        for type in ["coding.sessions.list", "coding.workspaces.list", "host.capabilities.get", "interaction.pending.list"] {
            let pending = await writes.prepare(binding: binding, command: RemoteCommand(type: type))
            XCTAssertNil(pending, type)
        }
    }

    func testOnlyAMatchingDefiniteAnswerRetiresTheID() async throws {
        let writes = PendingRemoteWrites(suite: makeSuite())
        let binding = TestBindings.make().id
        let command = RemoteCommand(type: "approval.respond", payload: .object(["requestId": .string("approval-1"), "decision": .string("allow_once")]))
        let pending = try await required(writes, binding, command)
        let retained: [RemoteEvent] = [
            RemoteEvent(eventType: "approval.respond.result"),
            RemoteEvent(operationId: OperationID.make(), eventType: "approval.respond.result"),
            RemoteEvent(operationId: pending.operation, eventType: "system.error"),
            RemoteEvent(operationId: pending.operation, eventType: "approval.respond.result", errorCode: "operation_outcome_unknown"),
            RemoteEvent(operationId: pending.operation, eventType: "approval.respond.result", errorCode: "operation_conflict")]
        for response in retained {
            await writes.acknowledge(pending, response: response)
            let again = await writes.prepare(binding: binding, command: command)
            XCTAssertEqual(again, pending, "\(response.eventType) \(response.errorCode ?? "-")")
        }
        await writes.acknowledge(pending, response: RemoteEvent(operationId: pending.operation, eventType: "approval.respond.result",
                                                                errorCode: "approval_not_found"))
        let fresh = try await required(writes, binding, command)
        XCTAssertNotEqual(fresh.operation, pending.operation, "A definite answer, even a refusal, retires the ID")
        // A late answer for the retired ID does not retire the new one.
        await writes.acknowledge(pending, response: RemoteEvent(operationId: pending.operation, eventType: "approval.respond.result"))
        let stillFresh = await writes.prepare(binding: binding, command: command)
        XCTAssertEqual(stillFresh, fresh)
        await writes.acknowledge(fresh, response: RemoteEvent(operationId: fresh.operation, eventType: "approval.respond.result"))
        let next = try await required(writes, binding, command)
        XCTAssertNotEqual(next.operation, fresh.operation)
    }

    func testAnExpiredIDIsReplacedOnTheNextAttempt() async throws {
        let writes = PendingRemoteWrites(suite: makeSuite())
        let binding = TestBindings.make().id
        let command = RemoteCommand(type: "coding.message.send", payload: .object(["text": .string("继续")]))
        let pending = try await required(writes, binding, command)
        // The host refuses IDs older than 30 days for good; keeping it would fail every retry.
        await writes.acknowledge(pending, response: RemoteEvent(eventType: "remote.error", errorCode: "operation_expired"))
        let next = try await required(writes, binding, command)
        XCTAssertNotEqual(next.operation, pending.operation)
    }

    func testIDsExpireAfterThirtyDays() async throws {
        let suite = makeSuite()
        let clock = TestClock(1_800_000_000)
        let writes = PendingRemoteWrites(suite: suite, now: { clock.date })
        let binding = TestBindings.make().id
        let command = RemoteCommand(type: "coding.session.create", payload: .object(["workspaceId": .string("w")]))
        let first = try await required(writes, binding, command)
        clock.advance(30 * 86_400 - 1)
        let withinWindow = await writes.prepare(binding: binding, command: command)
        XCTAssertEqual(withinWindow, first)
        clock.advance(2)
        let expired = try await required(writes, binding, command)
        XCTAssertNotEqual(expired.operation, first.operation, "Hosts refuse IDs older than 30 days, so a new one is issued")
        XCTAssertTrue(expired.operation.hasPrefix("v2.\(Int64(clock.now))."))
    }
}

final class RecentSessionStoreTests: XCTestCase {
    private func makeDefaults() throws -> UserDefaults {
        let suite = "com.mycodex.mobile.tests.recent." + UUID().uuidString
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }
        return try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    private func entry(_ target: String, _ mode: String, _ session: String, title: String = "合成会话") -> RecentSession {
        RecentSession(target: target, targetName: "合成电脑 / " + target, mode: mode, workspace: "w", workspaceName: "项目", session: session, title: title)
    }

    func testKeepsThreeMostRecentAndMovesRepeatToFront() throws {
        let defaults = try makeDefaults()
        let store = RecentSessionStore(defaults: defaults)
        let account = TestIDs.make()
        for index in 1...4 { store.record(entry("t", "coding", "s\(index)"), account: account) }
        XCTAssertEqual(store.list(account: account).map(\.session), ["s4", "s3", "s2"])
        let rows = store.record(entry("t", "coding", "s2", title: "新标题"), account: account)
        XCTAssertEqual(rows.map(\.session), ["s2", "s4", "s3"])
        XCTAssertEqual(rows.first?.title, "新标题", "A repeated conversation is stored once, with its latest title")
        store.record(entry("t", "office", "s4"), account: account)
        XCTAssertEqual(store.list(account: account).map(\.mode), ["office", "coding", "coding"], "Same session id in another mode is distinct")
        XCTAssertEqual(RecentSessionStore(defaults: defaults).list(account: account).count, 3)
        XCTAssertTrue(store.list(account: TestIDs.make()).isEmpty, "Accounts never share recent conversations")
    }

    func testLastForTargetPerModeAndLatest() throws {
        let store = RecentSessionStore(defaults: try makeDefaults())
        let account = TestIDs.make()
        store.record(entry("t1", "coding", "c1"), account: account)
        store.record(entry("t1", "office", "o1"), account: account)
        store.record(entry("t2", "coding", "c2"), account: account)
        XCTAssertEqual(store.lastForTarget(account: account, target: "t1", mode: "coding")?.session, "c1")
        XCTAssertEqual(store.lastForTarget(account: account, target: "t1", mode: "office")?.session, "o1")
        XCTAssertEqual(store.lastForTarget(account: account, target: "t1")?.session, "o1")
        XCTAssertEqual(store.lastForTarget(account: account, target: "t2")?.session, "c2")
        XCTAssertNil(store.lastForTarget(account: account, target: "t2", mode: "office"))
        XCTAssertNil(store.lastForTarget(account: TestIDs.make(), target: "t1"))
        // The per-target memory outlives the three-entry list.
        for index in 0..<3 { store.record(entry("t3", "coding", "x\(index)"), account: account) }
        XCTAssertEqual(store.lastForTarget(account: account, target: "t1", mode: "coding")?.session, "c1")
    }

    func testRecordWithoutRememberingKeepsTargetMemory() throws {
        let store = RecentSessionStore(defaults: try makeDefaults())
        let account = TestIDs.make()
        store.record(entry("t", "coding", "remembered"), account: account)
        let rows = store.record(entry("t", "coding", "visited"), account: account, rememberForTarget: false)
        XCTAssertEqual(rows.first?.session, "visited")
        XCTAssertEqual(store.lastForTarget(account: account, target: "t", mode: "coding")?.session, "remembered")
        XCTAssertEqual(store.lastForTarget(account: account, target: "t")?.session, "remembered")
    }
}
