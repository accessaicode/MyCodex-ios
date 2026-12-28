import XCTest
@testable import MyCodex

/// Submission snapshots: trimmed like Android, identical resends reuse their operation, and a
/// failed resolution never leaves a send stuck in memory.
final class DraftSubmissionTests: XCTestCase {
    private let key = DraftKey(bindingID: BindingID(tenantId: "11111111-1111-4111-8111-111111111111",
                                                    hostId: "22222222-2222-4222-8222-222222222222",
                                                    deviceId: "33333333-3333-4333-8333-333333333333"), mode: "coding", sessionId: "session")

    func testSubmissionSendsTrimmedTextAndTrimmedResendReusesTheOperation() async throws {
        let drafts = DraftStore(files: MemoryDraftFiles())
        _ = try await drafts.edit(key, text: "  运行检查\n\n", inputItems: [])
        let first = try await drafts.beginSubmission(key)
        XCTAssertEqual(first.text, "运行检查", "Android sends text.trim()")
        _ = try await drafts.resolveSubmission(key, requestId: first.requestId, outcome: .uncertain)
        _ = try await drafts.edit(key, text: "运行检查 ", inputItems: [])
        let resend = try await drafts.beginSubmission(key)
        XCTAssertEqual(resend.operationId, first.operationId, "Whitespace alone does not make a new operation")
    }

    func testFailedResolutionDoesNotBlockLaterSends() async throws {
        let files = FailingReadFiles()
        let drafts = DraftStore(files: files)
        _ = try await drafts.edit(key, text: "发送", inputItems: [])
        let submission = try await drafts.beginSubmission(key)
        files.failReads = true
        do { _ = try await drafts.resolveSubmission(key, requestId: submission.requestId, outcome: .rejected); XCTFail("The read fails") }
        catch { }
        files.failReads = false
        // The file still says "submitting", which a fresh load reports as uncertain; the send can go again.
        let next = try await drafts.beginSubmission(key)
        XCTAssertEqual(next.operationId, submission.operationId, "The unresolved send is retried as the same operation")
    }

    func testDraftsSavedBeforeDisplayNamesAndPositionsStillLoad() async throws {
        let files = MemoryDraftFiles()
        let operation = OperationID.make()
        let request = UUID().uuidString.lowercased()
        let item = #"{"type":"skill","name":"检查","path":"skills/check"}"#
        let json = #"{"schemaVersion":1,"revision":2,"text":"旧草稿","inputItems":["# + item + #"],"submission":{"requestId":""#
            + request + #"","operationId":""# + operation + #"","revision":1,"text":"旧草稿","inputItems":["# + item
            + #"],"status":"uncertain"},"readingAnchor":null}"#
        try files.write(Data(json.utf8), for: key)
        let drafts = DraftStore(files: files)
        let record = try await drafts.load(key)
        XCTAssertEqual(record.inputItems, [DraftInputItem(type: "skill", name: "检查", path: "skills/check")])
        XCTAssertNil(record.inputItems.first?.displayName)
        XCTAssertEqual(record.inputItems.first?.chipTitle, "技能 检查", "Without a display name the chip shows the name")
        XCTAssertNil(record.submission?.position)
        // The identical resend still reuses the old operation.
        let resend = try await drafts.beginSubmission(key)
        XCTAssertEqual(resend.operationId, operation)
    }

    func testDisplayNameIsKeptWithTheDraftAndNamesTheChip() async throws {
        let drafts = DraftStore(files: MemoryDraftFiles())
        let plugin = DraftInputItem(type: "mention", name: "synthetic-plugin", displayName: "合成插件", path: "/synthetic/plugins")
        _ = try await drafts.edit(key, text: "", inputItems: [plugin])
        let record = try await drafts.load(key)
        XCTAssertEqual(record.inputItems.first?.displayName, "合成插件")
        XCTAssertEqual(plugin.chipTitle, "插件 合成插件")
        XCTAssertEqual(plugin.removeLabel, "移除插件 合成插件")
        XCTAssertEqual(DraftInputItem(type: "skill", name: " ", displayName: "", path: "/skills/a").displayTitle, "/skills/a",
                       "Blank names fall back to the path like Android")
    }

    func testSendPositionIsRecordedOnceAndKeptByAnIdenticalResend() async throws {
        let drafts = DraftStore(files: MemoryDraftFiles())
        _ = try await drafts.edit(key, text: "定位", inputItems: [])
        let first = try await drafts.beginSubmission(key)
        XCTAssertNil(first.position)
        let recorded = try await drafts.recordSubmissionPosition(key, requestId: first.requestId, position: HistoryPosition(afterMessageId: "m1"))
        XCTAssertEqual(recorded?.position, HistoryPosition(afterMessageId: "m1"))
        let later = try await drafts.recordSubmissionPosition(key, requestId: first.requestId, position: HistoryPosition(afterMessageId: "m2"))
        XCTAssertEqual(later?.position, HistoryPosition(afterMessageId: "m1"), "The first known position wins")
        _ = try await drafts.resolveSubmission(key, requestId: first.requestId, outcome: .uncertain)
        let resend = try await drafts.beginSubmission(key)
        XCTAssertEqual(resend.operationId, first.operationId)
        XCTAssertEqual(resend.position, HistoryPosition(afterMessageId: "m1"), "A repeated send keeps what its first attempt knew")
        _ = try await drafts.resolveSubmission(key, requestId: resend.requestId, outcome: .uncertain)
        _ = try await drafts.edit(key, text: "另一条", inputItems: [])
        let other = try await drafts.beginSubmission(key)
        XCTAssertNil(other.position, "A new message has no position yet")
        let empty = HistoryPosition(afterMessageId: nil)
        _ = try await drafts.recordSubmissionPosition(key, requestId: other.requestId, position: empty)
        let saved = try await drafts.load(key)
        XCTAssertEqual(saved.submission?.position, empty, "An empty conversation is a known position")
    }
}

private final class FailingReadFiles: DraftFileStore, @unchecked Sendable {
    private let files = MemoryDraftFiles()
    private let lock = NSLock()
    private var failing = false
    var failReads: Bool { get { lock.withLock { failing } } set { lock.withLock { failing = newValue } } }
    func read(_ key: DraftKey) throws -> Data? {
        if failReads { throw PersistenceError.temporarilyUnavailable }
        return try files.read(key)
    }
    func write(_ data: Data, for key: DraftKey) throws { try files.write(data, for: key) }
    func removeAll(bindingID: BindingID) throws { try files.removeAll(bindingID: bindingID) }
}
