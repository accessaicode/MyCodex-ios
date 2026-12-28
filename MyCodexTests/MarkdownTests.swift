import XCTest
import UIKit
@testable import MyCodex

@MainActor
final class MarkdownTests: XCTestCase {
    func testHeadingsParagraphsListsAndCodeRemainReadable() async {
        let document = await MarkdownRenderer().parse("# 标题\n\n第一段 **重点** 和 *强调*。\n\n- 第一项\n- 第二项\n\n```swift\nlet text = \"中文\"\nprint(text)\n```\n\n尾段")
        XCTAssertFalse(document.isPlainTextFallback)
        XCTAssertTrue(document.text.contains("标题\n\n第一段 重点 和 强调。"))
        XCTAssertTrue(document.text.contains("• 第一项\n• 第二项"))
        XCTAssertTrue(document.text.contains("let text = \"中文\"\nprint(text)\n"))
        XCTAssertTrue(document.spans.contains { $0.style.heading == 1 })
        XCTAssertTrue(document.spans.contains { $0.style.bold })
        XCTAssertTrue(document.spans.contains { $0.style.italic })
        XCTAssertTrue(document.spans.contains { $0.style.code })
    }

    func testLinksOnlyAllowExplicitHTTPOrHTTPS() async throws {
        let document = await MarkdownRenderer().parse("[安全](https://example.test/path?q=1) [明文网页](http://example.test) [脚本](javascript:alert) [文件](file:///tmp/data) [本机](mycodex://pair) [邮件](mailto:x@example.test) [相对](/path)")
        XCTAssertEqual(document.spans.compactMap(\.link).map(\.scheme), ["https", "http"])
        for value in ["javascript:alert(1)", "data:text/html,test", "file:///tmp/x", "mycodex://pair", "/path", "https://user:secret@example.test", "https:"] {
            if let url = URL(string: value) { XCTAssertFalse(MarkdownRenderer.isSafeLink(url), value) }
        }
        let attributed = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        var links: [URL] = []
        attributed.enumerateAttribute(.link, in: NSRange(location: 0, length: attributed.length)) { value, _, _ in
            if let url = value as? URL { links.append(url) }
        }
        XCTAssertEqual(links.count, 2)
        XCTAssertTrue(links.allSatisfy(MarkdownRenderer.isSafeLink))
    }

    func testHTMLAndImagesAreTextWithoutExecutableAttributes() async {
        let source = "<script>alert('x')</script>\n\n![示意](https://example.test/image.png)\n\n<a href=\"mycodex://pair\">原始链接</a>"
        let document = await MarkdownRenderer().parse(source)
        XCTAssertTrue(document.text.contains("<script>"))
        XCTAssertTrue(document.text.contains("示意"))
        let attributed = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection())
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, _, _ in
            XCTAssertNil(attributes[.attachment])
            XCTAssertNil(attributes[.link])
        }
    }

    func testCodeAndBodyScaleForAccessibilitySizes() async throws {
        let document = await MarkdownRenderer().parse("正文 `code`\n\n```swift\nlet value = 1\n```")
        let normal = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
        let large = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge))
        for span in document.spans {
            let standardFont = try XCTUnwrap(normal.attribute(.font, at: span.range.lowerBound, effectiveRange: nil) as? UIFont)
            let largeFont = try XCTUnwrap(large.attribute(.font, at: span.range.lowerBound, effectiveRange: nil) as? UIFont)
            XCTAssertGreaterThan(largeFont.pointSize, standardFont.pointSize)
            if span.style.code { XCTAssertTrue(standardFont.fontDescriptor.symbolicTraits.contains(.traitMonoSpace)) }
        }
    }

    func testDeepQuotesFitNarrowColumnAtLargestAccessibilitySize() async throws {
        let document = await MarkdownRenderer().parse(String(repeating: "> ", count: 12) + "深层引用仍然可读，并且能够换行到下一行。")
        let attributed = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge))
        let quote = try XCTUnwrap(document.spans.first { $0.style.quoteDepth > 0 })
        let paragraph = try XCTUnwrap(attributed.attribute(.paragraphStyle, at: quote.range.lowerBound, effectiveRange: nil) as? NSParagraphStyle)
        let width: CGFloat = 160
        XCTAssertLessThan(paragraph.headIndent, width / 3)
        let storage = NSTextStorage(attributedString: attributed)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(layout); layout.addTextContainer(container)
        layout.ensureLayout(for: container)
        let glyphs = layout.glyphRange(for: container)
        XCTAssertEqual(glyphs.length, layout.numberOfGlyphs)
        var lineCount = 0
        layout.enumerateLineFragments(forGlyphRange: glyphs) { _, used, _, _, _ in
            lineCount += 1
            XCTAssertLessThanOrEqual(used.maxX, width + 1)
        }
        XCTAssertGreaterThan(lineCount, 1)
    }

    func testUnicodeRangesAndParagraphBoundariesDoNotSplitCharacters() async {
        let document = await MarkdownRenderer().parse("你好 👩🏽‍💻 **组合 e\u{301}**\n\n另一段")
        let attributed = MarkdownRenderer.attributedString(document, compatibleWith: UITraitCollection())
        XCTAssertEqual(attributed.string, "你好 👩🏽‍💻 组合 e\u{301}\n\n另一段")
        XCTAssertEqual(document.spans.last?.range.upperBound, attributed.length)
        for pair in zip(document.spans, document.spans.dropFirst()) { XCTAssertEqual(pair.0.range.upperBound, pair.1.range.lowerBound) }
    }

    func testCapacityAndUnsupportedTableFallbackPreserveExactSource() async {
        let inputs = [
            String(repeating: "中", count: MarkdownRenderer.maximumInputBytes / 3 + 1),
            String(repeating: "*a* ", count: MarkdownRenderer.maximumSpans + 1),
            String(repeating: "*", count: 32 * 1024 + 1),
            "| 列一 | 列二 |\n| --- | --- |\n| 值一 | 值二 |",
            " \n\n \t "
        ]
        for source in inputs {
            let document = await MarkdownRenderer().parse(source)
            XCTAssertTrue(document.isPlainTextFallback)
            XCTAssertEqual(document.text, source)
            XCTAssertTrue(document.spans.isEmpty)
        }
    }

    func testBoundedLargePlainDocumentCanRenderWithoutChangingContent() async {
        let source = String(repeating: "中文 abc ", count: 20_000)
        let document = await MarkdownRenderer().parse(source)
        XCTAssertFalse(document.isPlainTextFallback)
        XCTAssertLessThanOrEqual(document.spans.count, MarkdownRenderer.maximumSpans)
        // CommonMark trims a paragraph's trailing space; raw-copy remains the reader's source.
        XCTAssertEqual(document.text, source.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
