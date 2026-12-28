import Foundation

struct RecentSession: Codable, Equatable, Sendable {
    let target: String
    let targetName: String
    let mode: String
    let workspace: String?
    let workspaceName: String?
    let session: String
    let title: String
}

/// The three most recent conversations per account, and the last one per target and mode.
/// Mirrors Android `RecentSessions`; titles and IDs only, never message content.
final class RecentSessionStore: @unchecked Sendable {
    private let defaults: UserDefaults
    private let lock = NSLock()
    init(defaults: UserDefaults = .standard) { self.defaults = defaults }

    func list(account: String) -> [RecentSession] {
        lock.withLock { decodeList(defaults.data(forKey: key(account))) }
    }

    func lastForTarget(account: String, target: String, mode: String? = nil) -> RecentSession? {
        lock.withLock {
            let saved = defaults.data(forKey: key(account, target, mode ?? "latest")).flatMap { try? JSONDecoder().decode(RecentSession.self, from: $0) }
            if let saved, saved.target == target, mode == nil || saved.mode == mode { return saved }
            return decodeList(defaults.data(forKey: key(account))).first { $0.target == target && (mode == nil || $0.mode == mode) }
        }
    }

    @discardableResult
    func record(_ entry: RecentSession, account: String, rememberForTarget: Bool = true) -> [RecentSession] {
        lock.withLock {
            var rows = [entry]
            for row in decodeList(defaults.data(forKey: key(account))) where !rows.contains(where: {
                $0.target == row.target && $0.mode == row.mode && $0.session == row.session }) { rows.append(row) }
            rows = Array(rows.prefix(3))
            defaults.set(try? JSONEncoder().encode(rows), forKey: key(account))
            if rememberForTarget, let data = try? JSONEncoder().encode(entry) {
                defaults.set(data, forKey: key(account, entry.target, "latest"))
                defaults.set(data, forKey: key(account, entry.target, entry.mode))
            }
            return rows
        }
    }

    private func decodeList(_ data: Data?) -> [RecentSession] {
        guard let data else { return [] }
        return (try? JSONDecoder().decode([RecentSession].self, from: data)) ?? []
    }

    private func key(_ parts: String...) -> String { "mycodex.recent/" + parts.joined(separator: "/") }
}
