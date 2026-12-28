import CryptoKit
import Foundation

enum OperationID {
    /// `v2.<UTC Unix seconds>.<32 lowercase hex>`; hosts reject IDs older than 30 days.
    static func make(now: Date = Date()) -> String {
        "v2.\(Int64(now.timeIntervalSince1970)).\(UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: ""))"
    }

    static func isValid(_ value: String) -> Bool {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "v2", let seconds = Int64(parts[1]), seconds > 0, String(seconds) == parts[1],
              parts[2].count == 32 else { return false }
        return parts[2].utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

/// Durable operation IDs for writes the host must apply at most once. The same action on the
/// same target reuses its ID until the host answers it, across reconnects and app restarts.
actor PendingRemoteWrites {
    struct Pending: Equatable, Sendable { let key: String; let operation: String }
    static let protectedCommands: Set<String> = ["coding.message.send", "office.message.send", "coding.session.create",
        "office.session.create", "approval.respond", "tool.input.respond", "tool.input.cancel", "plan.execution.respond"]
    private static let storageKey = "mycodex.pendingWrites.v2"
    private static let retention: TimeInterval = 30 * 86_400
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date

    init(suite: String? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = suite.flatMap { UserDefaults(suiteName: $0) } ?? .standard; self.now = now
    }

    func prepare(binding: BindingID, command: RemoteCommand) -> Pending? {
        guard Self.protectedCommands.contains(command.type) else { return nil }
        let identity = [binding.tenantId, binding.hostId, binding.deviceId, command.type, Self.canonical(command.payload)].joined(separator: "\n")
        let key = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        var records = load()
        if let previous = records[key]?["operation"] as? String, OperationID.isValid(previous) { return Pending(key: key, operation: previous) }
        let operation = OperationID.make(now: now())
        records[key] = ["operation": operation, "time": now().timeIntervalSince1970]
        save(records)
        return Pending(key: key, operation: operation)
    }

    /// Only an answer that names this operation and is not an uncertain outcome retires the ID.
    func acknowledge(_ pending: Pending, response: RemoteEvent) {
        // The host refuses this (over 30-day-old) ID for good: the next attempt needs a new one.
        if response.errorCode == "operation_expired" { forget(pending); return }
        guard response.eventType != "system.error", response.operationId == pending.operation,
              !["operation_outcome_unknown", "operation_conflict", "operation_expired"].contains(response.errorCode ?? "") else { return }
        var records = load()
        guard records[pending.key]?["operation"] as? String == pending.operation else { return }
        records.removeValue(forKey: pending.key)
        save(records)
    }

    private func forget(_ pending: Pending) {
        var records = load()
        guard records[pending.key]?["operation"] as? String == pending.operation else { return }
        records.removeValue(forKey: pending.key)
        save(records)
    }

    private func load() -> [String: [String: Any]] {
        let cutoff = now().timeIntervalSince1970 - Self.retention
        return (defaults.dictionary(forKey: Self.storageKey) as? [String: [String: Any]] ?? [:])
            .filter { ($0.value["time"] as? TimeInterval ?? 0) > cutoff }
    }

    private func save(_ records: [String: [String: Any]]) { defaults.set(records, forKey: Self.storageKey) }

    static func canonical(_ value: JSONValue) -> String {
        switch value {
        case .object(let object): return "{" + object.keys.sorted().map { quote($0) + ":" + canonical(object[$0]!) }.joined(separator: ",") + "}"
        case .array(let array): return "[" + array.map(canonical).joined(separator: ",") + "]"
        case .string(let string): return quote(string)
        case .int(let number): return String(number)
        case .double(let number): return String(number)
        case .bool(let flag): return flag ? "true" : "false"
        case .null: return "null"
        }
    }

    private static func quote(_ value: String) -> String {
        String(decoding: (try? JSONEncoder().encode(value)) ?? Data("\"\"".utf8), as: UTF8.self)
    }
}
