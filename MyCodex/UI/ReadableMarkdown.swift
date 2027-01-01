import Foundation

/// Keep the original message for copy, export and byte-based pagination.
enum ReadableMarkdown {
    private static let prefix = try! NSRegularExpression(pattern: #"^([ \t]*)(?:(?:>[ \t]*+)++)?(?:#{1,6}[ \t]+|[-*+][ \t]+)?"#)
    // ```command``` on one line is inline code, not the start of a block.
    private static let fence = try! NSRegularExpression(pattern: #"^[ \t]*(`{3,}(?!.*`)|~{3,})"#)
    private static let rule = try! NSRegularExpression(pattern: #"^[ \t]*+(?:-{3,}|_{3,}|\*{3,}|[|][ \t]*+(?::?-{3,}:?|:-+:?|-+:)[ \t]*+[|]|[|]?[ \t]*+(?::?-{3,}:?|:-+:?|-+:)[ \t]*+(?:\|[ \t]*+(?::?-{3,}:?|:-+:?|-+:)[ \t]*+)++\|?)[ \t]*$"#)
    // Marks that may be part of the text stay: 2**10, src/**/*.ts, **kwargs, *.swift, __init__.py. So does
    // ~~deleted~~, which would be read as still valid without them.
    private static let inline = try! NSRegularExpression(pattern: [
        #"(?<!`)(`++)(.+?)(?<!`)\1(?!`)"#,
        #"!?\[([^\]]{1,512})\]\([^()\r\n]*+(?:\([^()\r\n]*+\)[^()\r\n]*+)*+\)"#,
        #"(?<![/\\*])(?!(?<=[0-9A-Za-z)\]])\*++[0-9A-Za-z(])(\*{2,3})(?![\s/\\*，。；：、！？）,;:!?)])((?:`[^`]*+`|[^`]){1,512}?)(?<![\s/\\(（\[\{,、])\4"#,
        #"(?<![\p{L}\p{N}*_/\\])([*_])(?![\s./\\])([^*_]+?)(?<![\s/\\(（,、])\6(?![\p{L}\p{N}*_])"#,
        #"(\\?\|)"#
    ].joined(separator: "|"))

    /// Without the marks inside a line; what stands in backticks is kept as it is.
    private static func unmarked(_ line: String, table: Bool = false) -> String {
        let text = NSMutableString(string: line)
        for match in inline.matches(in: line, range: NSRange(location: 0, length: text.length)).reversed() {
            func part(_ group: Int) -> String? {
                let range = match.range(at: group)
                return range.location == NSNotFound ? nil : (line as NSString).substring(with: range)
            }
            if let code = part(2) { text.replaceCharacters(in: match.range, with: table ? code.replacingOccurrences(of: "\\|", with: "|") : code) }
            else if let marked = part(3) ?? part(5) ?? part(7) { text.replaceCharacters(in: match.range, with: unmarked(marked)) }
            // "\|" is a pipe inside a cell.
            else if table { text.replaceCharacters(in: match.range, with: match.range.length == 1 ? "，" : "|") }
        }
        return text as String
    }
    static func display(_ source: String, assistant: Bool, enabled: Bool) -> String {
        guard enabled, assistant, !source.isEmpty else { return source }
        func range(_ text: String) -> NSRange { NSRange(location: 0, length: text.utf16.count) }
        func separator(_ line: String) -> Bool { rule.firstMatch(in: line, range: range(line)) != nil }
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var marker: String?
        var table = false
        var indented = false
        var result: [String] = []
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = marker {
                if trimmed.count >= open.count && trimmed.allSatisfy({ $0 == open.first }) { marker = nil }
                else { result.append(line) }
                continue
            }
            indented = (line.hasPrefix("    ") || line.hasPrefix("\t")) &&
                (indented || index == 0 || lines[index - 1].trimmingCharacters(in: .whitespaces).isEmpty)
            if indented { result.append(line); continue }
            if let match = fence.firstMatch(in: line, range: range(line)) {
                marker = (line as NSString).substring(with: match.range(at: 1))
                table = false
                continue
            }
            if separator(line) { table = line.contains("|"); continue }
            table = trimmed.contains("|") && (table || (trimmed.hasPrefix("|") && trimmed.hasSuffix("|")) ||
                (index + 1 < lines.count && lines[index + 1].contains("|") && separator(lines[index + 1])))
            var body = line
            if table {
                body = trimmed
                if body.hasPrefix("|") { body.removeFirst() }
                if body.hasSuffix("|") { body.removeLast() }
                body = body.trimmingCharacters(in: .whitespaces)
            }
            // In a table, "#", ">" or "-" is what its first cell says.
            result.append(unmarked(table ? body : prefix.stringByReplacingMatches(in: body, range: range(body), withTemplate: "$1"), table: table))
        }
        let readable = result.joined(separator: "\n")
        return readable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source : readable
    }
}
