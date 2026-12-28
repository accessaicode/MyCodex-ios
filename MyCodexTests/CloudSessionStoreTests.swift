import Foundation
import XCTest
@testable import MyCodex

final class CloudSessionStoreTests: XCTestCase {
    func testSaveReadAndChangeStream() async throws {
        let secrets = MemorySecrets()
        let store = CloudSessionStore(store: secrets)
        let empty = try await store.read()
        XCTAssertNil(empty)
        let changes = await store.changes()
        var iterator = changes.makeAsyncIterator()
        let session = Self.session(token: "token-1")
        try await store.save(session)
        XCTAssertNotNil(secrets.contents[CloudSessionStore.account])
        let restored = try await CloudSessionStore(store: secrets).read()
        XCTAssertEqual(restored, session)
        let signedIn = await iterator.next()
        XCTAssertEqual(signedIn, .some(session.identity))
        XCTAssertEqual(session.identity.deviceLabel, String(session.deviceId.prefix(8)))

        try await store.updateIdentifierIfCurrent(token: "token-1", identifier: "renamed@example.test")
        let renamed = await iterator.next()
        XCTAssertEqual(renamed??.identifier, "renamed@example.test")
        let stored = try await store.read()
        XCTAssertEqual(stored?.identifier, "renamed@example.test")
        XCTAssertEqual(stored?.accessToken, "token-1")

        try await store.clearIfCurrent(token: "token-1")
        let cleared = await iterator.next()
        XCTAssertEqual(cleared, .some(nil))
        XCTAssertNil(secrets.contents[CloudSessionStore.account])
    }

    func testStaleTokenCannotClearOrRenameNewerSession() async throws {
        let store = CloudSessionStore(store: MemorySecrets())
        let newer = Self.session(token: "token-new")
        try await store.save(newer)
        let changes = await store.changes()
        try await store.clearIfCurrent(token: "token-old")
        try await store.updateIdentifierIfCurrent(token: "token-old", identifier: "stale@example.test")
        try await store.updateIdentifierIfCurrent(token: "token-new", identifier: "")
        try await store.updateIdentifierIfCurrent(token: "token-new", identifier: newer.identifier)
        let current = try await store.read()
        XCTAssertEqual(current, newer)
        // None of the ignored calls was published; the next change is the real sign-out.
        try await store.clearIfCurrent(token: "token-new")
        var iterator = changes.makeAsyncIterator()
        let first = await iterator.next()
        XCTAssertEqual(first, .some(nil))
    }

    func testUnreadableRecordsAreReportedAndOnlyDiscardedExplicitly() async throws {
        let invalid: [Data] = [
            Data("not json".utf8),
            try JSONEncoder().encode(CloudSession(accountId: "not-a-uuid", deviceId: TestIDs.make(), accessToken: "t", identifier: "")),
            try JSONEncoder().encode(CloudSession(accountId: TestIDs.make(), deviceId: TestIDs.make(), accessToken: "", identifier: "")),
            try JSONEncoder().encode(CloudSession(accountId: TestIDs.make(), deviceId: TestIDs.make(), accessToken: String(repeating: "t", count: 4_097), identifier: "")),
            Data(repeating: 32, count: 8_193)]
        for data in invalid {
            let secrets = MemorySecrets()
            try secrets.write(data, account: CloudSessionStore.account)
            let store = CloudSessionStore(store: secrets)
            do { _ = try await store.read(); XCTFail("Unreadable session must not look signed out") }
            catch { XCTAssertEqual(error as? PersistenceError, .corruptRecord) }
            try await store.clearIfCurrent(token: "t")
            XCTAssertEqual(secrets.contents[CloudSessionStore.account], data, "A failed read never deletes the record")
            try await store.discardUnreadable()
            XCTAssertNil(secrets.contents[CloudSessionStore.account])
        }
    }

    func testLockedKeychainIsTemporaryAndKeepsSession() async throws {
        let secrets = MemorySecrets()
        let store = CloudSessionStore(store: secrets)
        let session = Self.session(token: "token-1")
        try await store.save(session)
        secrets.locked = true
        do { _ = try await store.read(); XCTFail("Locked storage must not look signed out") }
        catch { XCTAssertEqual(error as? PersistenceError, .temporarilyUnavailable) }
        try await store.clearIfCurrent(token: "token-1")
        secrets.locked = false
        let restored = try await store.read()
        XCTAssertEqual(restored, session)
    }

    private static func session(token: String) -> CloudSession {
        CloudSession(accountId: TestIDs.make(), deviceId: TestIDs.make(), accessToken: token, identifier: "someone@example.test")
    }
}
