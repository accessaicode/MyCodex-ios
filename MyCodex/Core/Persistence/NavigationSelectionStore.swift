import Foundation

struct NavigationSelection: Codable, Equatable, Sendable {
    let schemaVersion: Int
    var revision: UInt64
    var workspaceID: String?
    var sessionID: String?
    static let empty = NavigationSelection(schemaVersion: 1, revision: 0, workspaceID: nil, sessionID: nil)
}

/// A separate protected directory prevents navigation records colliding with any host session ID.
/// Inject a distinct file-store instance in tests, even when drafts also use an in-memory store.
actor NavigationSelectionStore {
    private let files: any DraftFileStore
    private var removedBindings = Set<BindingID>()
    init(files: any DraftFileStore = ProtectedDraftFiles(directory:
        URL.applicationSupportDirectory.appendingPathComponent("MyCodex/Navigation", isDirectory: true))) {
        self.files = files
    }

    func load(binding: BindingID, mode: RemoteMode) throws -> NavigationSelection {
        guard !removedBindings.contains(binding) else { throw PersistenceError.bindingNotFound }
        let key = key(binding: binding, mode: mode)
        try key.validate()
        guard let data = try files.read(key) else { return .empty }
        guard data.count <= 16_384 else { throw PersistenceError.recordTooLarge }
        let record: NavigationSelection
        do { record = try JSONDecoder().decode(NavigationSelection.self, from: data) }
        catch { throw PersistenceError.corruptRecord }
        try validate(record)
        return record
    }

    @discardableResult
    func select(binding: BindingID, mode: RemoteMode, workspaceID: String?, sessionID: String?) throws -> NavigationSelection {
        // Reading first preserves corrupt/new-schema or temporarily inaccessible records.
        var record = try load(binding: binding, mode: mode)
        guard record.workspaceID != workspaceID || record.sessionID != sessionID else { return record }
        record.workspaceID = workspaceID; record.sessionID = sessionID
        try increment(&record)
        try write(record, binding: binding, mode: mode)
        return record
    }

    /// A late missing-target response must not erase a newer explicit selection.
    @discardableResult
    func prune(binding: BindingID, mode: RemoteMode, expected: NavigationSelection,
               workspaceID: String?, sessionID: String?) throws -> Bool {
        var record = try load(binding: binding, mode: mode)
        guard record == expected else { return false }
        record.workspaceID = workspaceID; record.sessionID = sessionID
        try increment(&record)
        try write(record, binding: binding, mode: mode)
        return true
    }

    /// Forgetting an explicitly removed target also fences a restore already awaiting the host.
    func forgetWorkspace(_ workspaceID: String, binding: BindingID, mode: RemoteMode) throws {
        let record = try load(binding: binding, mode: mode)
        guard record.workspaceID == workspaceID else { return }
        _ = try prune(binding: binding, mode: mode, expected: record, workspaceID: nil, sessionID: nil)
    }

    func removeAll(bindingID: BindingID) throws {
        removedBindings.insert(bindingID)
        try files.removeAll(bindingID: bindingID)
    }
    func activateVerifiedBinding(_ bindingID: BindingID) { removedBindings.remove(bindingID) }

    private func key(binding: BindingID, mode: RemoteMode) -> DraftKey {
        DraftKey(bindingID: binding, mode: mode.rawValue, sessionId: "navigation-selection-v1")
    }
    private func increment(_ record: inout NavigationSelection) throws {
        guard record.revision < UInt64.max else { throw PersistenceError.corruptRecord }
        record.revision += 1
    }
    private func validate(_ record: NavigationSelection) throws {
        guard record.schemaVersion == 1 else { throw PersistenceError.unsupportedSchema }
        guard record.sessionID == nil || record.workspaceID != nil else { throw PersistenceError.corruptRecord }
        for value in [record.workspaceID, record.sessionID].compactMap({ $0 }) {
            guard !value.isEmpty, value.utf8.count <= 1024, !value.contains("\0") else { throw PersistenceError.corruptRecord }
        }
    }
    private func write(_ record: NavigationSelection, binding: BindingID, mode: RemoteMode) throws {
        try validate(record)
        try files.write(JSONEncoder().encode(record), for: key(binding: binding, mode: mode))
    }
}
