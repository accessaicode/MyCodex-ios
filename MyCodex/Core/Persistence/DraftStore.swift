import CryptoKit
import Foundation

struct DraftKey: Codable, Hashable, Sendable {
    let bindingID: BindingID
    let mode: String
    let sessionId: String
    private let workspaceId: String?
    private let draftId: UUID?
    private let titlePurpose: String?

    init(bindingID: BindingID, mode: String, sessionId: String) {
        self.bindingID = bindingID
        self.mode = mode
        self.sessionId = sessionId
        workspaceId = nil
        draftId = nil
        titlePurpose = nil
    }

    private init(bindingID: BindingID, mode: String, workspaceId: String, draftId: UUID) {
        self.bindingID = bindingID
        self.mode = mode
        self.workspaceId = workspaceId
        self.draftId = draftId
        sessionId = ""
        titlePurpose = nil
    }

    private init(bindingID: BindingID, mode: String, workspaceId: String, sourceSessionId: String?) {
        self.bindingID = bindingID; self.mode = mode; self.workspaceId = workspaceId
        sessionId = sourceSessionId ?? ""; draftId = nil
        titlePurpose = sourceSessionId == nil ? "create" : "fork"
    }
    static func title(bindingID: BindingID, mode: String, workspaceId: String, sourceSessionId: String? = nil) -> DraftKey {
        DraftKey(bindingID: bindingID, mode: mode, workspaceId: workspaceId, sourceSessionId: sourceSessionId)
    }
    var isTitle: Bool { titlePurpose != nil }

    static func newConversation(bindingID: BindingID, mode: String, workspaceId: String,
                                draftId: UUID) -> DraftKey {
        DraftKey(bindingID: bindingID, mode: mode, workspaceId: workspaceId, draftId: draftId)
    }

    var filename: String {
        // Keep existing task-draft filenames byte-for-byte stable across this schema addition.
        var components = [mode, sessionId, workspaceId ?? "", draftId?.uuidString ?? ""]
        if let titlePurpose { components += ["title", titlePurpose] }
        let bytes = components.reduce(into: Data()) { output, value in
            output.append(contentsOf: value.utf8)
            output.append(0)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    func validate() throws {
        guard ["coding", "office"].contains(mode),
              [bindingID.tenantId, bindingID.hostId, bindingID.deviceId].allSatisfy({ UUID(uuidString: $0) != nil }),
              sessionId.utf8.count <= 1024, !sessionId.contains("\0"),
              workspaceId?.utf8.count ?? 0 <= 1024, workspaceId?.contains("\0") != true,
              titlePurpose == nil
                ? ((!sessionId.isEmpty && workspaceId == nil && draftId == nil) ||
                   (sessionId.isEmpty && workspaceId?.isEmpty == false && draftId != nil))
                : (workspaceId?.isEmpty == false && draftId == nil &&
                   ((titlePurpose == "create" && sessionId.isEmpty) || (titlePurpose == "fork" && !sessionId.isEmpty))) else {
            throw PersistenceError.corruptRecord
        }
    }
}

struct DraftInputItem: Codable, Equatable, Sendable {
    let type: String
    let name: String?
    /// Android `CodingInputAttachment.displayName`, the catalog's name for people. Drafts saved
    /// before it was kept have none and fall back to the name or path.
    let displayName: String?
    let path: String

    init(type: String, name: String?, displayName: String? = nil, path: String) {
        self.type = type; self.name = name; self.displayName = displayName; self.path = path
    }
    /// Android `CodingAttachmentKind.displayText()`: catalog items of type "skill" are skills.
    var kindTitle: String { type == "skill" ? "技能" : "插件" }
    /// Android reads `displayName ?: name ?: path`, blank values counting as missing.
    var displayTitle: String {
        [displayName, name].lazy.compactMap { $0 }.first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? path
    }
    /// Android `CodingAttachmentChip` label: "插件 名称".
    var chipTitle: String { kindTitle + " " + displayTitle }
    /// Android chip action and content description: "移除插件 名称".
    var removeLabel: String { "移除" + chipTitle }
}

/// Android `CodingHistoryPosition`: where the conversation ended when a message was sent; only
/// messages after `afterMessageId` can be that message. A nil ID means the conversation was empty.
struct HistoryPosition: Codable, Equatable, Sendable {
    let afterMessageId: String?
}

struct DraftTitle: Equatable, Sendable {
    let text: String
    let revision: UInt64
}

enum SubmissionStatus: String, Codable, Sendable {
    case submitting, accepted, rejected, uncertain
}

struct DraftSubmission: Codable, Equatable, Sendable {
    let requestId: String
    let operationId: String
    let revision: UInt64
    var text: String
    var inputItems: [DraftInputItem]
    var status: SubmissionStatus
    /// Where the history ended when this message was first sent; nil until known. Kept with the
    /// draft so a send whose result was uncertain can still be recognised after leaving the chat.
    var position: HistoryPosition? = nil
}

struct DraftRecord: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var revision: UInt64
    var text: String
    var inputItems: [DraftInputItem]
    var submission: DraftSubmission?
    var readingAnchor: String?
    /// How far the anchor message's top is below the top of the list; negative inside a long message.
    var readingOffset: Double? = nil
    /// Which long messages were shown in full, wherever the reader left the chat.
    var messageExpansion: MessageExpansion? = nil

    static let empty = DraftRecord(schemaVersion: 1, revision: 0, text: "", inputItems: [],
                                   submission: nil, readingAnchor: nil)
}

protocol DraftFileStore: Sendable {
    func read(_ key: DraftKey) throws -> Data?
    func write(_ data: Data, for key: DraftKey) throws
    func removeAll(bindingID: BindingID) throws
}

actor DraftStore {
    /// The independent submitted snapshot can double the saved text size.
    static let maximumTextBytes = 4 * 1024 * 1024
    static let maximumRecordBytes = 16 * 1024 * 1024
    private let files: any DraftFileStore
    private let now: @Sendable () -> Date
    private var activeSubmissions: [DraftKey: String] = [:]
    private var removedBindings: Set<BindingID> = []

    init(files: any DraftFileStore = ProtectedDraftFiles.applicationDefault(), now: @escaping @Sendable () -> Date = { Date() }) {
        self.files = files; self.now = now
    }

    func loadTitle(_ key: DraftKey) throws -> String {
        try titleSnapshot(key).text
    }
    func titleSnapshot(_ key: DraftKey) throws -> DraftTitle {
        guard key.isTitle else { throw PersistenceError.corruptRecord }
        let record = try load(key)
        guard record.submission == nil, record.inputItems.isEmpty else { throw PersistenceError.corruptRecord }
        return DraftTitle(text: record.text, revision: record.revision)
    }
    @discardableResult
    func saveTitle(_ title: String, key: DraftKey) throws -> DraftTitle {
        _ = try loadTitle(key)
        let record = try edit(key, text: title, inputItems: [])
        return DraftTitle(text: record.text, revision: record.revision)
    }
    func clearTitle(_ key: DraftKey, matching submittedTitle: DraftTitle) throws {
        guard try titleSnapshot(key) == submittedTitle else { return }
        _ = try edit(key, text: "", inputItems: [])
    }

    func load(_ key: DraftKey) throws -> DraftRecord {
        try key.validate()
        guard !removedBindings.contains(key.bindingID) else { throw PersistenceError.bindingNotFound }
        guard let data = try files.read(key) else { return .empty }
        var record = try decode(data)
        if let submission = record.submission, submission.status == .submitting,
           activeSubmissions[key] != submission.requestId {
            record.submission?.status = .uncertain
            try persist(record, key: key)
        }
        return record
    }

    @discardableResult
    func edit(_ key: DraftKey, text: String, inputItems: [DraftInputItem]) throws -> DraftRecord {
        try validateContent(text: text, items: inputItems)
        var record = try load(key)
        guard record.text != text || record.inputItems != inputItems else { return record }
        try incrementRevision(&record)
        record.text = text
        record.inputItems = inputItems
        try persist(record, key: key)
        return record
    }

    /// Returning from this method is the permission to put this exact snapshot on the wire.
    ///
    /// After an uncertain result (including a restart during a send) the draft can be sent again.
    /// Sending the identical text and items reuses the uncertain submission's operation ID, so the
    /// host applies the message at most once; a changed draft is a new operation. Android gets the
    /// same guarantee from `PendingRemoteWrites`, keyed by the payload.
    func beginSubmission(_ key: DraftKey) throws -> DraftSubmission {
        guard !key.isTitle else { throw PersistenceError.corruptRecord }
        var record = try load(key)
        // `load` turns a submission that is no longer in flight into `.uncertain`.
        guard record.submission?.status != .submitting else { throw PersistenceError.submissionInProgress }
        guard !record.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || !record.inputItems.isEmpty else {
            throw PersistenceError.emptySubmission
        }
        // Android sends `text.trim()`; the trimmed text is also what an identical resend compares.
        let text = record.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let operation = Self.reusableOperation(after: record.submission, text: text, inputItems: record.inputItems, now: now())
        // A repeated send keeps what its first attempt knew: had that attempt landed, the message
        // would sit before today's end of the conversation.
        let submission = DraftSubmission(requestId: UUID().uuidString.lowercased(),
            operationId: operation ?? OperationID.make(now: now()), revision: record.revision,
            text: text, inputItems: record.inputItems, status: .submitting,
            position: operation == nil ? nil : record.submission?.position)
        record.submission = submission
        try persist(record, key: key)
        activeSubmissions[key] = submission.requestId
        return submission
    }

    @discardableResult
    func resolveSubmission(_ key: DraftKey, requestId: String, outcome: SubmissionStatus) throws -> DraftRecord {
        guard outcome != .submitting else { throw PersistenceError.submissionMismatch }
        // Whatever happens below, this request is no longer in flight in memory; otherwise a
        // failed read would block every later send until the app restarts.
        defer { if activeSubmissions[key] == requestId { activeSubmissions.removeValue(forKey: key) } }
        var record = try load(key)
        guard var submission = record.submission, submission.requestId == requestId else {
            throw PersistenceError.submissionMismatch
        }
        if submission.status == .accepted || submission.status == .rejected {
            guard submission.status == outcome else { throw PersistenceError.submissionMismatch }
            return record
        }
        submission.status = outcome
        if outcome == .accepted {
            if record.revision == submission.revision {
                try incrementRevision(&record)
                record.text = ""
                record.inputItems = []
            }
            submission.text = ""
            submission.inputItems = []
        }
        record.submission = submission
        // If acknowledgement persistence fails, subsequent loading recovers as uncertain.
        activeSubmissions.removeValue(forKey: key)
        try persist(record, key: key)
        return record
    }

    /// Android `recordSubmissionPosition`: keeps the first known history position of a send.
    @discardableResult
    func recordSubmissionPosition(_ key: DraftKey, requestId: String, position: HistoryPosition) throws -> DraftSubmission? {
        guard position.afterMessageId?.utf8.count ?? 0 <= 4096 else { throw PersistenceError.recordTooLarge }
        var record = try load(key)
        guard var submission = record.submission, submission.requestId == requestId else { return nil }
        guard submission.position == nil else { return submission }
        submission.position = position
        record.submission = submission
        try persist(record, key: key)
        return submission
    }

    /// The operation ID an identical resend after an uncertain result must reuse. Hosts refuse IDs
    /// older than 30 days, so an expired one cannot be retried and the resend is a new operation.
    static func reusableOperation(after previous: DraftSubmission?, text: String, inputItems: [DraftInputItem], now: Date) -> String? {
        // Builds before trimming saved the raw text; compare trimmed so their resend still matches.
        guard let previous, previous.status == .uncertain,
              previous.text.trimmingCharacters(in: .whitespacesAndNewlines) == text, previous.inputItems == inputItems,
              OperationID.isValid(previous.operationId),
              let seconds = previous.operationId.split(separator: ".").dropFirst().first.flatMap({ Int64($0) }),
              now.timeIntervalSince1970 - Double(seconds) < operationRetention else { return nil }
        return previous.operationId
    }
    static let operationRetention: TimeInterval = 30 * 86_400

    func saveReadingAnchor(_ key: DraftKey, messageId: String?, offset: Double? = nil, expansion: MessageExpansion? = nil) throws {
        guard messageId?.utf8.count ?? 0 <= 4096, offset?.isFinite ?? true, expansion?.isValid ?? true else { throw PersistenceError.recordTooLarge }
        var record = try load(key)
        record.readingAnchor = messageId
        record.readingOffset = messageId == nil ? nil : offset
        if let expansion { record.messageExpansion = expansion }
        try persist(record, key: key)
    }

    func removeAll(bindingID: BindingID) throws {
        try files.removeAll(bindingID: bindingID)
        removedBindings.insert(bindingID)
        activeSubmissions = activeSubmissions.filter { $0.key.bindingID != bindingID }
    }

    /// A fresh verified pairing can reopen a previously removed binding's local namespace.
    func activateVerifiedBinding(_ bindingID: BindingID) {
        removedBindings.remove(bindingID)
    }

    private func decode(_ data: Data) throws -> DraftRecord {
        guard data.count <= Self.maximumRecordBytes else { throw PersistenceError.recordTooLarge }
        struct Header: Decodable { let schemaVersion: Int }
        let record: DraftRecord
        do {
            let header = try JSONDecoder().decode(Header.self, from: data)
            guard header.schemaVersion == 1 else { throw PersistenceError.unsupportedSchema }
            record = try JSONDecoder().decode(DraftRecord.self, from: data)
        } catch let error as PersistenceError { throw error }
        catch { throw PersistenceError.corruptRecord }
        try validateContent(text: record.text, items: record.inputItems)
        guard record.readingAnchor?.utf8.count ?? 0 <= 4096, record.messageExpansion?.isValid ?? true else { throw PersistenceError.corruptRecord }
        if let submission = record.submission {
            guard UUID(uuidString: submission.requestId) != nil, OperationID.isValid(submission.operationId) || UUID(uuidString: submission.operationId) != nil,
                  submission.revision <= record.revision,
                  submission.position?.afterMessageId?.utf8.count ?? 0 <= 4096 else { throw PersistenceError.corruptRecord }
            try validateContent(text: submission.text, items: submission.inputItems)
        }
        return record
    }

    private func validateContent(text: String, items: [DraftInputItem]) throws {
        guard text.utf8.count <= Self.maximumTextBytes, items.count <= 64,
              items.allSatisfy({ ["mention", "skill"].contains($0.type) && !$0.path.isEmpty &&
                  $0.path.utf8.count <= 16_384 && $0.name?.utf8.count ?? 0 <= 4096 &&
                  $0.displayName?.utf8.count ?? 0 <= 4096 }) else {
            throw PersistenceError.recordTooLarge
        }
    }

    private func incrementRevision(_ record: inout DraftRecord) throws {
        guard record.revision < UInt64.max else { throw PersistenceError.revisionExhausted }
        record.revision += 1
    }

    private func persist(_ record: DraftRecord, key: DraftKey) throws {
        let data = try JSONEncoder().encode(record)
        guard data.count <= Self.maximumRecordBytes else { throw PersistenceError.recordTooLarge }
        try files.write(data, for: key)
    }
}
