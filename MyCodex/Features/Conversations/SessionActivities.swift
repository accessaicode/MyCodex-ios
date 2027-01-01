import Foundation

private extension JSONValue {
    func activityText(_ key: String, limit: Int) throws -> String {
        guard let text = self[key].stringValue, text.utf16.count <= limit else { throw TransportError.invalidResponse }
        return text
    }
}

struct SessionActivity: Sendable {
    let id: String
    let command: Bool
    let running: Bool
    let progress: String
    let summary: String

    init(_ json: JSONValue) throws {
        id = try json.activityText("id", limit: 32)
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw TransportError.invalidResponse }
        let kind = try json.requiredString("kind")
        command = kind == "command"
        let names = ["command": "命令", "file": "文件更改", "search": "联网搜索", "tool": "工具", "agent": "子代理"]
        let status = try json.requiredString("status")
        running = status == "running"
        let states = ["running": "执行中", "completed": "已完成", "failed": "失败", "stopped": "已停止"]
        guard let name = names[kind], let state = states[status] else { throw TransportError.invalidResponse }
        var values = [state]
        if json["elapsedMs"] != .null {
            guard let ms = json["elapsedMs"].intValue, ms >= 0 else { throw TransportError.invalidResponse }
            values.append(ms < 1000 ? "\(ms) 毫秒" : "\(ms / 1000) 秒")
        }
        if json["exitCode"] != .null {
            guard let code = json["exitCode"].intValue else { throw TransportError.invalidResponse }
            values.append("退出码 \(code)")
        }
        progress = values.joined(separator: "，")
        let label = try json.activityText("label", limit: 160)
        summary = [name, label, progress].filter { !$0.isEmpty }.joined(separator: "，")
    }
}

struct SessionActivities: Sendable {
    let rows: [SessionActivity]
    let limited: Bool
    let historyUnavailable: Bool

    init(_ json: JSONValue) throws {
        guard let items = json["activities"].arrayValue, items.count <= 40,
              let limited = json["limited"].boolValue, let unavailable = json["historyUnavailable"].boolValue
        else { throw TransportError.invalidResponse }
        rows = try items.map(SessionActivity.init)
        guard Set(rows.map(\.id)).count == rows.count else { throw TransportError.invalidResponse }
        self.limited = limited
        historyUnavailable = unavailable
    }
}

struct CommandActivity: Sendable {
    let row: SessionActivity
    let command: String
    let directory: String
    let cursor: String
    let more: Bool
    let truncated: Bool
    let available: Bool
    let chunks: [String]

    var readingBlocks: [String] {
        // Windows line ends are one Character, which does not equal "\n".
        func ends(_ character: Character?) -> Bool { character == "\n" || character == "\r\n" }
        var result: [String] = []
        var tail = ""
        for chunk in chunks {
            if tail.utf16.count >= 8192 {
                result.append(tail)
                tail = ends(chunk.first) ? String(chunk.dropFirst()) : chunk
            } else { tail += chunk }
            if let end = tail.lastIndex(where: ends) {
                // A line end that arrives alone is no row of its own.
                if end > tail.startIndex { result.append(String(tail[..<end])) }
                tail = String(tail[tail.index(after: end)...])
            }
        }
        if !tail.isEmpty { result.append(tail) }
        return result
    }

    init(_ json: JSONValue, id: String, previous: CommandActivity?, loadMore: Bool = true) throws {
        row = try SessionActivity(json)
        let next = try json.activityText("cursor", limit: 64)
        let chunk = try json.activityText("output", limit: 4096)
        guard row.id == id, row.command, !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let more = json["more"].boolValue, let reset = json["reset"].boolValue,
              let available = json["outputAvailable"].boolValue, let truncated = json["truncated"].boolValue
        else { throw TransportError.invalidResponse }
        command = try json.activityText("command", limit: 8192)
        directory = try json.activityText("directory", limit: 2048)
        self.truncated = truncated
        self.available = available
        let old = reset ? nil : previous
        guard old == nil || old?.row.id == id, chunk.isEmpty || next != old?.cursor,
              !more || !chunk.isEmpty || (old?.more == true && !loadMore && next == old?.cursor)
        else { throw TransportError.invalidResponse }
        if let old, old.more, !loadMore {
            // A status refresh leaves the next page for the reader.
            cursor = old.cursor
            self.more = true
            chunks = old.chunks
        } else {
            cursor = next
            self.more = more
            var output = old?.chunks ?? []
            if !chunk.isEmpty { output.append(chunk) }
            guard output.reduce(0, { $0 + $1.utf16.count }) <= 65536 else { throw TransportError.invalidResponse }
            chunks = output
        }
    }
}
