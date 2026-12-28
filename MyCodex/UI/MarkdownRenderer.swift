import Foundation
import UIKit

struct MarkdownStyle: Equatable, Sendable {
    var heading = 0
    var code = false
    var bold = false
    var italic = false
    var strikethrough = false
    var quoteDepth = 0
}

struct MarkdownDocument: Sendable {
    struct Span: Sendable {
        let range: Range<Int>
        let style: MarkdownStyle
        let link: URL?
    }
    let text: String
    let spans: [Span]
    let isPlainTextFallback: Bool

    fileprivate static func plain(_ source: String) -> Self {
        Self(text: source, spans: [], isPlainTextFallback: true)
    }
}

/// Foundation parses only in this actor. UIKit attributes are constructed separately on MainActor.
actor MarkdownRenderer {
    static let maximumInputBytes = 2 * 1024 * 1024
    static let maximumSpans = 8192
    private static let maximumSyntaxMarkers = 32 * 1024

    func parse(_ source: String) -> MarkdownDocument {
        guard source.utf8.count <= Self.maximumInputBytes, !Task.isCancelled else { return .plain(source) }
        // Bound parser work before Foundation allocates runs for highly fragmented input.
        var markers = 0
        for scalar in source.unicodeScalars where "*_`~[]<>!|#\n".unicodeScalars.contains(scalar) {
            markers += 1
            if markers > Self.maximumSyntaxMarkers { return .plain(source) }
        }
        do {
            let parsed = try AttributedString(markdown: source, options: .init(allowsExtendedAttributes: false, interpretedSyntax: .full, failurePolicy: .throwError))
            var text = "", spans: [MarkdownDocument.Span] = []
            var utf16Count = 0, byteCount = 0
            var previousBlock: Int?, previousListItem: Int?
            func append(_ content: String, style: MarkdownStyle = MarkdownStyle(), link: URL? = nil) throws {
                guard !content.isEmpty else { return }
                byteCount += content.utf8.count
                guard byteCount <= Self.maximumInputBytes, spans.count < Self.maximumSpans else { throw RenderFailure.capacity }
                let next = utf16Count + content.utf16.count
                spans.append(.init(range: utf16Count..<next, style: style, link: link))
                utf16Count = next; text.append(content)
            }
            for run in parsed.runs {
                guard !Task.isCancelled else { return .plain(source) }
                var style = MarkdownStyle()
                let inline = run.inlinePresentationIntent ?? []
                style.code = inline.contains(.code)
                style.bold = inline.contains(.stronglyEmphasized)
                style.italic = inline.contains(.emphasized)
                style.strikethrough = inline.contains(.strikethrough)
                let components = run.presentationIntent?.components ?? []
                var listItem: Int?, ordinal: Int?, ordered = false, listDepth = 0
                for component in components {
                    switch component.kind {
                    case .header(let level): style.heading = min(6, max(1, level))
                    case .codeBlock: style.code = true
                    case .blockQuote: style.quoteDepth = min(8, style.quoteDepth + 1)
                    case .listItem(let number): if listItem == nil { listItem = component.identity; ordinal = number }
                    case .orderedList: if listDepth == 0 { ordered = true }; listDepth += 1
                    case .unorderedList: listDepth += 1
                    case .table, .tableCell, .tableHeaderRow, .tableRow:
                        // Tables need a layout that preserves column relationships; source is unambiguous.
                        return .plain(source)
                    default: break
                    }
                }
                let block = components.first?.identity
                if !text.isEmpty, block != previousBlock {
                    let separator = listItem != nil && previousListItem != nil ? "\n" : "\n\n"
                    try append(text.hasSuffix("\n") ? "\n" : separator)
                }
                if let listItem, listItem != previousListItem {
                    let prefix = String(repeating: "  ", count: min(8, max(0, listDepth - 1))) + (ordered ? "\(ordinal ?? 1). " : "• ")
                    try append(prefix, style: style)
                }
                var content = String(parsed[run.range].characters)
                if run.imageURL != nil { content = content.isEmpty ? "[图片]" : "[图片：\(content)]" }
                let link = run.link.flatMap { Self.isSafeLink($0) && !style.code ? $0 : nil }
                try append(content, style: style, link: link)
                previousBlock = block; previousListItem = listItem
            }
            // Preserve whitespace-only documents, which Markdown may otherwise erase.
            guard !text.isEmpty || source.isEmpty else { return .plain(source) }
            return MarkdownDocument(text: text, spans: spans, isPlainTextFallback: false)
        } catch { return .plain(source) }
    }

    nonisolated static func isSafeLink(_ url: URL) -> Bool {
        guard url.absoluteString.utf8.count <= 8192,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil else { return false }
        return true
    }

    @MainActor static func attributedString(_ document: MarkdownDocument, compatibleWith traits: UITraitCollection) -> NSAttributedString {
        let result = NSMutableAttributedString(string: document.text, attributes: [
            .font: UIFont.preferredFont(forTextStyle: .body, compatibleWith: traits), .foregroundColor: UIColor.label
        ])
        for span in document.spans {
            guard span.range.lowerBound >= 0, span.range.upperBound <= result.length else { continue }
            let style = span.style
            let textStyle: UIFont.TextStyle = switch style.heading {
            case 1: .title1
            case 2: .title2
            case 3: .title3
            case 4...: .headline
            default: .body
            }
            var font: UIFont
            if style.code {
                font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .monospacedSystemFont(ofSize: 17, weight: style.bold ? .semibold : .regular), compatibleWith: traits)
            } else {
                font = .preferredFont(forTextStyle: textStyle, compatibleWith: traits)
                var symbolicTraits = font.fontDescriptor.symbolicTraits
                if style.bold || style.heading > 0 { symbolicTraits.insert(.traitBold) }
                if style.italic { symbolicTraits.insert(.traitItalic) }
                if let descriptor = font.fontDescriptor.withSymbolicTraits(symbolicTraits) { font = UIFont(descriptor: descriptor, size: 0) }
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byWordWrapping
            // Keep nested quotations readable in a narrow column at accessibility font sizes.
            paragraph.headIndent = min(CGFloat(style.quoteDepth) * 6, 24)
            paragraph.firstLineHeadIndent = paragraph.headIndent
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph]
            if style.strikethrough { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let link = span.link, isSafeLink(link) { attributes[.link] = link; attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            result.addAttributes(attributes, range: NSRange(location: span.range.lowerBound, length: span.range.count))
        }
        return result
    }

    private enum RenderFailure: Error { case capacity }
}
