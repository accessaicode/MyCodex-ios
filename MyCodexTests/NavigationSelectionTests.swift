import XCTest
@testable import MyCodex

@MainActor
final class NavigationSelectionTests: XCTestCase {
    func testFreshStoreRestoresSelectionsIsolatedByBindingAndMode() async throws {
        let files = NavigationFiles()
        let store = NavigationSelectionStore(files: files)
        let first = binding(), second = binding()
        try await store.select(binding: first, mode: .coding, workspaceID: "project-a", sessionID: "chat-a")
        try await store.select(binding: first, mode: .office, workspaceID: "office-a", sessionID: nil)
        try await store.select(binding: second, mode: .coding, workspaceID: "project-b", sessionID: "chat-b")
        let reopened = NavigationSelectionStore(files: files)
        let coding = try await reopened.load(binding: first, mode: .coding)
        let office = try await reopened.load(binding: first, mode: .office)
        let other = try await reopened.load(binding: second, mode: .coding)
        XCTAssertEqual(coding.workspaceID, "project-a"); XCTAssertEqual(coding.sessionID, "chat-a")
        XCTAssertEqual(office.workspaceID, "office-a"); XCTAssertNil(office.sessionID)
        XCTAssertEqual(other.workspaceID, "project-b"); XCTAssertEqual(other.sessionID, "chat-b")
    }

    func testUnknownSchemaAndCorruptDataCannotBeOverwrittenBySelection() async throws {
        for raw in [Data(#"{"schemaVersion":2,"revision":1,"workspaceID":"existing"}"#.utf8), Data("not-json".utf8)] {
            let files = NavigationFiles(), selected = binding()
            let store = NavigationSelectionStore(files: files)
            try await store.select(binding: selected, mode: .coding, workspaceID: "existing", sessionID: nil)
            files.replaceOnlyRecord(raw)
            let writes = files.writes
            do {
                _ = try await store.select(binding: selected, mode: .coding, workspaceID: "new", sessionID: nil)
                XCTFail("Unrecoverable records must be preserved")
            } catch {
                let failure = error as? PersistenceError
                XCTAssertTrue(failure == .unsupportedSchema || failure == .corruptRecord)
            }
            XCTAssertEqual(files.writes, writes)
            XCTAssertEqual(files.onlyRecord, raw)
        }
    }

    func testReadFailurePreservesExistingSelectionAndNeverWritesEmptyState() async throws {
        let files = NavigationFiles(), selected = binding()
        let store = NavigationSelectionStore(files: files)
        try await store.select(binding: selected, mode: .coding, workspaceID: "project", sessionID: "chat")
        let original = files.onlyRecord, writes = files.writes
        files.failReads = true
        do {
            _ = try await store.select(binding: selected, mode: .coding, workspaceID: nil, sessionID: nil)
            XCTFail("Failed reads cannot be treated as missing state")
        } catch { XCTAssertEqual(error as? PersistenceError, .temporarilyUnavailable) }
        XCTAssertEqual(files.onlyRecord, original); XCTAssertEqual(files.writes, writes)
        files.failReads = false
        let recovered = try await store.load(binding: selected, mode: .coding)
        XCTAssertEqual(recovered.sessionID, "chat")
    }

    func testLateMissingTargetCannotClearNewerSelection() async throws {
        let store = NavigationSelectionStore(files: NavigationFiles()), selected = binding()
        let restoring = try await store.select(binding: selected, mode: .coding, workspaceID: "old", sessionID: "old-chat")
        try await store.select(binding: selected, mode: .coding, workspaceID: "new", sessionID: "new-chat")
        let pruned = try await store.prune(binding: selected, mode: .coding, expected: restoring, workspaceID: nil, sessionID: nil)
        XCTAssertFalse(pruned)
        let saved = try await store.load(binding: selected, mode: .coding)
        XCTAssertEqual(saved.workspaceID, "new"); XCTAssertEqual(saved.sessionID, "new-chat")
    }

    func testRemovalFencesInFlightRestoreAndKeepsOtherWorkspaceSelection() async throws {
        let store = NavigationSelectionStore(files: NavigationFiles()), selected = binding()
        let restoring = try await store.select(binding: selected, mode: .coding, workspaceID: "removed", sessionID: "chat")
        try await store.forgetWorkspace("removed", binding: selected, mode: .coding)
        let stale = try await store.prune(binding: selected, mode: .coding, expected: restoring, workspaceID: "removed", sessionID: "chat")
        XCTAssertFalse(stale)
        let cleared = try await store.load(binding: selected, mode: .coding)
        XCTAssertNil(cleared.workspaceID); XCTAssertNil(cleared.sessionID)
        try await store.select(binding: selected, mode: .coding, workspaceID: "other", sessionID: "other-chat")
        try await store.forgetWorkspace("removed", binding: selected, mode: .coding)
        let other = try await store.load(binding: selected, mode: .coding)
        XCTAssertEqual(other.sessionID, "other-chat")
    }

    func testRemovingBindingRejectsLateWritesAndVerifiedRepairStartsEmpty() async throws {
        let store = NavigationSelectionStore(files: NavigationFiles()), removed = binding(), retained = binding()
        try await store.select(binding: removed, mode: .coding, workspaceID: "removed", sessionID: "chat")
        try await store.select(binding: retained, mode: .coding, workspaceID: "retained", sessionID: nil)
        try await store.removeAll(bindingID: removed)
        do {
            _ = try await store.select(binding: removed, mode: .coding, workspaceID: "late", sessionID: nil)
            XCTFail("Removed bindings must reject stale page saves")
        } catch { XCTAssertEqual(error as? PersistenceError, .bindingNotFound) }
        let remaining = try await store.load(binding: retained, mode: .coding)
        XCTAssertEqual(remaining.workspaceID, "retained")
        await store.activateVerifiedBinding(removed)
        let repaired = try await store.load(binding: removed, mode: .coding)
        XCTAssertEqual(repaired, .empty)
    }

    func testProtectedNavigationDirectoryCannotCollideWithHostSessionID() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Navigation-" + UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let selected = binding()
        let drafts = DraftStore(files: ProtectedDraftFiles(directory: directory.appendingPathComponent("Drafts", isDirectory: true)))
        let navigation = NavigationSelectionStore(files: ProtectedDraftFiles(directory: directory.appendingPathComponent("Navigation", isDirectory: true)))
        let key = DraftKey(bindingID: selected, mode: "coding", sessionId: "navigation-selection-v1")
        try await drafts.edit(key, text: "Host session with same literal ID", inputItems: [])
        try await navigation.select(binding: selected, mode: .coding, workspaceID: "project", sessionID: key.sessionId)
        let draft = try await drafts.load(key)
        let restored = try await navigation.load(binding: selected, mode: .coding)
        XCTAssertEqual(draft.text, "Host session with same literal ID")
        XCTAssertEqual(restored.sessionID, key.sessionId)
        try await navigation.removeAll(bindingID: selected)
        let untouched = try await drafts.load(key)
        XCTAssertEqual(untouched.text, draft.text)
    }

    private func binding() -> BindingID {
        BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString)
    }
}

private final class NavigationFiles: DraftFileStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [DraftKey: Data] = [:]
    private var readFailure = false
    private var writeCount = 0
    var failReads: Bool { get { lock.withLock { readFailure } } set { lock.withLock { readFailure = newValue } } }
    var writes: Int { lock.withLock { writeCount } }
    var onlyRecord: Data? { lock.withLock { values.values.first } }
    func replaceOnlyRecord(_ data: Data) { lock.withLock { if let key = values.keys.first { values[key] = data } } }
    func read(_ key: DraftKey) throws -> Data? {
        try lock.withLock { if readFailure { throw PersistenceError.temporarilyUnavailable }; return values[key] }
    }
    func write(_ data: Data, for key: DraftKey) { lock.withLock { values[key] = data; writeCount += 1 } }
    func removeAll(bindingID: BindingID) { lock.withLock { values = values.filter { $0.key.bindingID != bindingID } } }
}
