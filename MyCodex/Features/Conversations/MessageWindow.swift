import Foundation

/// Stores complete host pages so eviction never invents cursors for a partial page.
struct MessageWindow {
    enum Direction { case replace, older, newer }
    private(set) var pages: [MessagePage] = []
    static let maximumMessages = 500
    static let maximumBytes = 8 * 1_024 * 1_024
    var messages: [ConversationMessage] {
        var seen = Set<String>()
        return pages.flatMap(\.messages).filter { seen.insert($0.id).inserted }
    }
    var older: String? { pages.first?.older }
    var newer: String? { pages.last?.newer }
    var hasOlder: Bool { pages.first?.hasOlder == true }
    var hasNewer: Bool { pages.last?.hasNewer == true }
    var revision: String? { pages.last?.revision }
    var tailConnected: Bool { pages.last?.tailConnected == true }
    /// Only the newest loaded page knows the tail; older pages never change it.
    var latestAssistantMessageID: String? { pages.last?.latestAssistantMessageID }

    mutating func merge(_ page: MessagePage, direction: Direction, protecting: Set<String> = []) throws {
        var candidate = self
        if direction != .replace, let old = revision, let new = page.revision, old != new {
            throw TransportError.remote("history_changed")
        }
        candidate.update(from: page)
        switch direction {
        case .replace: candidate.pages = [page]
        case .older: candidate.pages.insert(page, at: 0)
        case .newer: candidate.pages.append(page)
        }
        while candidate.pages.count > 5 || candidate.messages.count > Self.maximumMessages || candidate.pages.flatMap(\.messages).reduce(0, { $0 + $1.content.utf8.count }) > Self.maximumBytes {
            let index = direction == .older ? candidate.pages.count - 1 : 0
            guard candidate.pages.count > 1,
                  Set(candidate.pages[index].messages.map(\.id)).isDisjoint(with: protecting) else {
                throw TransportError.remote("reading_window_full")
            }
            candidate.pages.remove(at: index)
        }
        self = candidate
    }
    var visibleMessages: [ConversationMessage] { messages }

    /// Whether replacing the window with `page` would remove a protected message that is shown
    /// now (the one VoiceOver focus or an open menu sits on).
    func wouldDrop(_ protecting: Set<String>, replacingWith page: MessagePage) -> Bool {
        guard !protecting.isEmpty else { return false }
        let shown = Set(pages.flatMap(\.messages).map(\.id)).intersection(protecting)
        return !shown.isEmpty && !shown.isSubset(of: Set(page.messages.map(\.id)))
    }
    /// Updates the messages already in the window from `page` without changing which pages are
    /// loaded, so no message disappears and every cursor stays valid.
    mutating func update(from page: MessagePage) {
        let updates = Dictionary(page.messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard !updates.isEmpty else { return }
        pages = pages.map { original in
            var updated = original
            updated.messages = original.messages.map { updates[$0.id] ?? $0 }
            return updated
        }
    }
}

actor MessageContentReader {
    struct Page: Sendable { let text: String; let index: Int; let complete: Bool; let isFullText: Bool }
    private var repository: ConversationRepository
    private let session: String
    private let message: ConversationMessage
    private struct Cursor { let value: String; let offset: Int64 }
    private var cursors: [Int: Cursor] = [:]
    private var cursorOrder: [Int] = []
    private(set) var current: Page?
    init(repository: ConversationRepository, session: String, message: ConversationMessage) {
        self.repository = repository; self.session = session; self.message = message
    }
    /// Reads further parts through another connection to the same target (cursors stay valid
    /// for this message version).
    func use(_ repository: ConversationRepository) { self.repository = repository }
    func load(index: Int) async throws -> Page {
        guard index >= 0 else { throw TransportError.invalidResponse }
        if !message.truncated {
            let page = try localPage(index: index)
            current = page; return page
        }
        let collectFull = message.totalBytes <= 2 * 1_024 * 1_024
        var position = collectFull ? 0 : (cursors.keys.filter { $0 <= index }.max() ?? 0)
        var cursor: String? = position == 0 ? nil : cursors[position]?.value
        var text = ""
        var previousLoaded: Int64 = position == 0 ? 0 : (cursors[position]?.offset ?? 0)
        while true {
            try Task.checkCancellation()
            let chunk = try await readChunk(cursor: cursor, previousLoaded: previousLoaded)
            previousLoaded = chunk.loaded
            if let next = chunk.next { remember(next, at: position + 1, offset: chunk.loaded) }
            if collectFull {
                guard text.utf8.count + chunk.text.utf8.count <= 2 * 1_024 * 1_024 else { throw TransportError.remote("content_size_changed") }
                text += chunk.text
            } else if position == index { text = chunk.text }
            if chunk.complete || (!collectFull && position == index) {
                guard collectFull || position == index else { throw TransportError.remote("message_content_changed") }
                let page = Page(text: text, index: collectFull ? 0 : index, complete: chunk.complete, isFullText: collectFull && chunk.complete)
                current = page; return page
            }
            cursor = chunk.next; position += 1
        }
    }
    /// Android "保存完整消息": streams every chunk to a protected file without holding it in memory.
    func export(to url: URL) async throws {
        guard message.truncated else {
            try Data(message.content.utf8).write(to: url, options: [.atomic, .completeFileProtection]); return
        }
        guard FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.protectionKey: FileProtectionType.complete]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var cursor: String?
        var loaded: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try await readChunk(cursor: cursor, previousLoaded: loaded)
            try handle.write(contentsOf: Data(chunk.text.utf8))
            loaded = chunk.loaded
            if chunk.complete { return }
            cursor = chunk.next
        }
    }
    private struct Chunk { let text: String; let complete: Bool; let next: String?; let loaded: Int64 }
    /// Every chunk must continue exactly where the previous one ended for this message version.
    private func readChunk(cursor: String?, previousLoaded: Int64) async throws -> Chunk {
        let response = try await repository.content(session: session, message: message, cursor: cursor)
        guard let chunk = response["text"].stringValue, chunk.utf8.count <= 256 * 1_024,
              let complete = response["complete"].boolValue else { throw TransportError.invalidResponse }
        guard let version = response["contentVersion"].nonemptyString, version == message.version,
              response["sessionId"].stringValue == session, response["messageId"].stringValue == message.id else {
            throw TransportError.remote("message_content_changed")
        }
        guard let loaded = response["loadedUtf8Bytes"].intValue,
              let total = response["totalUtf8Bytes"].intValue,
              total == message.totalBytes, loaded >= Int64(chunk.utf8.count), loaded <= total,
              loaded - Int64(chunk.utf8.count) == previousLoaded, !complete || loaded == total else { throw TransportError.remote("message_content_changed") }
        let next = response["nextCursor"].nonemptyString
        guard complete || (next != nil && next != cursor && !chunk.isEmpty) else { throw TransportError.invalidResponse }
        if let next { guard next.utf8.count <= 256 * 1_024 else { throw TransportError.invalidResponse } }
        return Chunk(text: chunk, complete: complete, next: next, loaded: loaded)
    }
    private func localPage(index: Int) throws -> Page {
        let bytes = message.content.utf8
        if bytes.count <= 2 * 1_024 * 1_024 {
            return Page(text: message.content, index: 0, complete: true, isFullText: true)
        }
        let size = 256 * 1_024
        guard index <= Int.max / size, index * size < bytes.count else { throw TransportError.invalidResponse }
        var start = bytes.index(bytes.startIndex, offsetBy: index * size)
        while start < bytes.endIndex, bytes[start] & 0xC0 == 0x80 { bytes.formIndex(after: &start) }
        var end = bytes.index(bytes.startIndex, offsetBy: min(bytes.count, (index + 1) * size))
        while end < bytes.endIndex, bytes[end] & 0xC0 == 0x80 { bytes.formIndex(after: &end) }
        return Page(text: String(decoding: bytes[start..<end], as: UTF8.self), index: index,
                    complete: end == bytes.endIndex, isFullText: false)
    }
    private func remember(_ cursor: String, at index: Int, offset: Int64) {
        cursors[index] = Cursor(value: cursor, offset: offset); cursorOrder.removeAll { $0 == index }; cursorOrder.append(index)
        while cursors.count > 128 || cursors.values.reduce(0, { $0 + $1.value.utf8.count }) > 256 * 1_024 {
            cursors.removeValue(forKey: cursorOrder.removeFirst())
        }
    }
}
