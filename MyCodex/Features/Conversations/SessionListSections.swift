import Foundation

/// The session list's date headings, in this order (Android `SessionDateGroup`).
enum SessionDateGroup: Int, CaseIterable, Sendable {
    case today, yesterday, lastWeek, earlier

    var title: String {
        switch self {
        case .today: "今天"
        case .yesterday: "昨天"
        case .lastWeek: "最近 7 天"
        case .earlier: "更早"
        }
    }

    /// The group of a session last active at `date`, by the phone's calendar days: a time ahead of
    /// the phone's clock is today, a missing one is 更早.
    static func containing(_ date: Date?, now: Date, calendar: Calendar) -> SessionDateGroup {
        guard let date else { return .earlier }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? .max
        return switch days {
        case ...0: .today
        case 1: .yesterday
        case 2...6: .lastWeek
        default: .earlier
        }
    }
}

/// What the session list shows: the host's sessions matching the search, under date headings.
enum SessionListSections {
    struct Section: Equatable {
        let group: SessionDateGroup
        let sessions: [Conversation]
    }

    /// Keeps the host's order within a group; empty groups are left out.
    static func make(_ sessions: [Conversation], query: String, now: Date = Date(), calendar: Calendar = .current) -> [Section] {
        let groups = Dictionary(grouping: sessions.filter { matches($0, query: query) }) {
            SessionDateGroup.containing($0.lastActivity, now: now, calendar: calendar)
        }
        return SessionDateGroup.allCases.compactMap { group in groups[group].map { Section(group: group, sessions: $0) } }
    }

    /// A title search on this phone, ignoring case and surrounding blanks.
    static func matches(_ session: Conversation, query: String) -> Bool {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return query.isEmpty || session.title.range(of: query, options: .caseInsensitive) != nil
    }
}
