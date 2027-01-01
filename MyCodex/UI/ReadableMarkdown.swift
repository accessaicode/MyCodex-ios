import Foundation

/// Keep the original message for copy, export and byte-based pagination.
enum ReadableMarkdown {
    private static let prefix = try! NSRegularExpression(pattern: #"^([ \t]*)(?:(?:>[ \t]*+)++)?(?:#{1,6}[ \t]+|[-*+][ \t]+)?"#)
    private static let fence = try! NSRegularExpression(pattern: #"^[ \t]*(`{3,}|~{3,})"#)
    private static let rule = try! NSRegularExpression(pattern: #"^[ \t]*+(?:-{3,}|_{3,}|\*{3,}|[|]?[ \t]*+:?-{3,}:?[ \t]*+(?:\|[ \t]*+:?-{3,}:?[ \t]*+)++\|?)[ \t]*$"#)
    private static let inline = try! NSRegularExpression(pattern: #"`([^`]+)`|!?\[([^\]]{1,512})\]\([^()\r\n]*+(?:\([^()\r\n]*+\)[^()\r\n]*+)*+\)|(\*\*|~~|(?<!\w)__)(?=\S)(.{1,512}?)(?<!\s)\3|(?<![\w*_])([*_])(?=\S)([^*_]+?)(?<!\s)\5(?![\w*_])|(\|)"#)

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
            let plain = prefix.stringByReplacingMatches(in: body, range: range(body), withTemplate: "$1")
            let text = NSMutableString(string: plain)
            for match in inline.matches(in: plain, range: range(plain)).reversed() {
                if let group = [1, 2, 4, 6].first(where: { match.range(at: $0).location != NSNotFound }) {
                    text.replaceCharacters(in: match.range, with: (plain as NSString).substring(with: match.range(at: group)))
                } else if table { text.replaceCharacters(in: match.range, with: "，") }
            }
            result.append(text as String)
        }
        let readable = result.joined(separator: "\n")
        return readable.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? source : readable
    }
}
