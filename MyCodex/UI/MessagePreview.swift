import Foundation

/// Bounds TextKit work before a message enters a scrolling cell.
enum MessagePreview {
    static let maximumBytes = 8 * 1024
    /// When a message is folded, and to how many lines (Android `MessageCollapseRule`).
    struct CollapseRule: Equatable {
        /// Folded when the text has more UTF-16 units than this …
        let characters: Int
        /// … or at least this many line breaks.
        let lineBreaks: Int
        /// The lines a folded message shows.
        let lines: Int
    }
    /// What the user and the assistant wrote folds only when it is really long; tool, system and
    /// unknown messages stay compact.
    static func collapseRule(role: String) -> CollapseRule {
        isConversation(role) ? CollapseRule(characters: 600, lineBreaks: 16, lines: 12)
            : CollapseRule(characters: 120, lineBreaks: 6, lines: 6)
    }
    static func isConversation(_ role: String) -> Bool { role == "user" || role == "assistant" }
    static func isCollapsible(_ content: String, role: String) -> Bool {
        let rule = collapseRule(role: role)
        if content.utf16.count > rule.characters { return true }
        var breaks = 0
        for byte in content.utf8 where byte == 0x0A {
            breaks += 1
            if breaks >= rule.lineBreaks { return true }
        }
        return false
    }
    /// Folding goes by the text on screen: a reply that is long only because of its links has nothing more to show.
    static func isCollapsible(_ message: ConversationMessage, simplifyMarkdown: Bool) -> Bool {
        guard isCollapsible(message.content, role: message.role) else { return false }
        return isCollapsible(readable(message, simplifyMarkdown: simplifyMarkdown), role: message.role)
    }
    /// What a list row shows of a message.
    static func readable(_ message: ConversationMessage, simplifyMarkdown: Bool) -> String {
        ReadableMarkdown.display(text(message.content), assistant: message.role == "assistant", enabled: simplifyMarkdown)
    }
    /// Android `TruncatedMessageNoticeText` / `TruncatedMessageCopyNoticeText`.
    static let truncatedNotice = "仅显示开头"
    static let truncatedCopyNotice = "（以上仅为开头部分，不是完整内容。）"
    /// Android `messageExpansionLabel`.
    static func expansionTitle(expanded: Bool) -> String { expanded ? "收起" : "展开全文" }
    static func text(_ source: String) -> String {
        guard source.utf8.count > maximumBytes else { return source }
        var end = source.startIndex
        while end < source.endIndex {
            let next = source.index(after: end)
            if source.utf8.distance(from: source.startIndex, to: next) > maximumBytes { break }
            end = next
        }
        if end == source.startIndex {
            // A single pathological grapheme may exceed the entire cell budget.
            // Split only this case at a scalar boundary; the reader retains every original byte.
            end = source.utf8.index(source.startIndex, offsetBy: maximumBytes)
            while source.utf8[end] & 0xC0 == 0x80 { source.utf8.formIndex(before: &end) }
        }
        return String(source[..<end])
    }
}

/// Which long messages show their full text. The latest assistant reply starts expanded and stays
/// so when a newer one arrives, so text never folds up while it is being read; what the reader
/// expanded or collapsed always wins. Saved with the chat's draft, because the reading position
/// depends on it (Android `messageExpansion`).
struct MessageExpansion: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable { let id: String; let expanded: Bool }
    /// Only the latest ones are kept: one chat can go on for months.
    static let limit = 200
    /// Oldest first. A message that is not listed is folded.
    private(set) var entries: [Entry] = []

    var isValid: Bool { entries.count <= Self.limit && entries.allSatisfy { $0.id.utf8.count <= 4096 } }
    func isExpanded(_ id: String) -> Bool { entries.first { $0.id == id }?.expanded ?? false }
    /// Records the conversation's current latest reply. `reading` messages are never forgotten:
    /// folding them would move the reader.
    mutating func noteLatestReply(_ id: String?, reading: Set<String> = []) {
        guard let id, !entries.contains(where: { $0.id == id }) else { return }
        set(id, expanded: true, reading: reading)
    }
    mutating func toggle(_ id: String, reading: Set<String> = []) { set(id, expanded: !isExpanded(id), reading: reading) }
    /// Shows messages as they were when the reader left them; a choice made since then stays.
    mutating func restore(_ saved: MessageExpansion) {
        let known = Set(entries.map(\.id))
        entries = Array((saved.entries.filter { !known.contains($0.id) } + entries).suffix(Self.limit))
    }
    private mutating func set(_ id: String, expanded: Bool, reading: Set<String>) {
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, expanded: expanded))
        if entries.count > Self.limit, let oldest = entries.firstIndex(where: { $0.id != id && !reading.contains($0.id) }) { entries.remove(at: oldest) }
    }
}
