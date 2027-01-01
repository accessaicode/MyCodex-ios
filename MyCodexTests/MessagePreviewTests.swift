import XCTest
@testable import MyCodex

final class MessagePreviewTests: XCTestCase {
    func testSmallAndExactBudgetTextRemainByteIdentical() {
        for source in ["", "中文 e\u{301} 👩🏽‍💻", String(repeating: "x", count: MessagePreview.maximumBytes)] {
            XCTAssertEqual(Array(MessagePreview.text(source).utf8), Array(source.utf8))
        }
    }
    func testNormalUnicodeCharactersAreNotSplitAtBudget() {
        for tail in ["e\u{301}", "👩🏽‍💻", "👨‍👩‍👧‍👦", "🇨🇳", "中文"] {
            let source = String(repeating: "a", count: 8191) + tail + String(repeating: "尾", count: 200)
            let preview = MessagePreview.text(source)
            XCTAssertLessThanOrEqual(preview.utf8.count, MessagePreview.maximumBytes)
            XCTAssertFalse(preview.isEmpty)
            XCTAssertTrue(source.utf8.starts(with: preview.utf8))
            XCTAssertEqual(preview, String(source.prefix(preview.count)))
        }
    }
    func testSingleHugeGraphemeCannotExpandCellBudget() {
        let source = "a" + String(repeating: "\u{301}", count: 200_000)
        XCTAssertEqual(source.count, 1)
        let preview = MessagePreview.text(source)
        XCTAssertFalse(preview.isEmpty)
        XCTAssertLessThanOrEqual(preview.utf8.count, MessagePreview.maximumBytes)
        XCTAssertNotNil(String(data: Data(preview.utf8), encoding: .utf8))
        XCTAssertTrue(source.utf8.starts(with: preview.utf8))
        XCTAssertGreaterThan(source.utf8.count, MessagePreview.maximumBytes)
    }
    func testFoldingGoesByTheSimplifiedText() throws {
        let links = String(repeating: "[文档](https://example.org/" + String(repeating: "a", count: 90) + ")\n", count: 8)
        for (role, folds) in [("assistant", false), ("user", true)] {
            let message = try ConversationMessage(.object(["id": .string("m"), "role": .string(role), "content": .string(links)]))
            XCTAssertEqual(MessagePreview.isCollapsible(message, simplifyMarkdown: true), folds, role)
            XCTAssertTrue(MessagePreview.isCollapsible(message, simplifyMarkdown: false), role)
        }
    }
    /// Android `CodingMessage.isCollapsible`: what the user and the assistant wrote folds over 600
    /// UTF-16 units or from 16 line breaks, anything else over 120 units or from six.
    func testLongMessagesCollapseLikeAndroid() {
        for (roles, characters, breaks, lines) in [(["user", "assistant"], 600, 16, 12), (["tool", "system", "unknown", "future"], 120, 6, 6)] {
            for role in roles {
                XCTAssertFalse(MessagePreview.isCollapsible(String(repeating: "中", count: characters), role: role), role)
                XCTAssertTrue(MessagePreview.isCollapsible(String(repeating: "中", count: characters + 1), role: role), role)
                XCTAssertTrue(MessagePreview.isCollapsible(String(repeating: "👍", count: characters / 2 + 1), role: role), "Kotlin counts UTF-16 units")
                XCTAssertFalse(MessagePreview.isCollapsible(String(repeating: "行\n", count: breaks - 1), role: role), role)
                XCTAssertTrue(MessagePreview.isCollapsible(String(repeating: "行\n", count: breaks), role: role), role)
                XCTAssertTrue(MessagePreview.isCollapsible(String(repeating: "行\r\n", count: breaks), role: role), "Windows line endings count too")
                XCTAssertEqual(MessagePreview.collapseRule(role: role).lines, lines, role)
            }
        }
        XCTAssertEqual(MessagePreview.expansionTitle(expanded: false), "展开全文")
        XCTAssertEqual(MessagePreview.expansionTitle(expanded: true), "收起")
    }
    /// The latest reply starts expanded and stays so after a newer one; the reader's choice wins.
    func testTheLatestReplyStaysExpandedUntilTheReaderFoldsIt() {
        var expansion = MessageExpansion()
        expansion.noteLatestReply(nil)
        XCTAssertFalse(expansion.isExpanded("a1"))
        expansion.noteLatestReply("a1"); XCTAssertTrue(expansion.isExpanded("a1"))
        expansion.noteLatestReply("a2")
        XCTAssertTrue(expansion.isExpanded("a1"), "It does not fold up while it is being read")
        XCTAssertTrue(expansion.isExpanded("a2")); XCTAssertFalse(expansion.isExpanded("earlier"))

        expansion.toggle("a2")
        XCTAssertFalse(expansion.isExpanded("a2"))
        expansion.noteLatestReply("a2"); XCTAssertFalse(expansion.isExpanded("a2"), "The reader folded it")
        expansion.toggle("a2"); XCTAssertTrue(expansion.isExpanded("a2"))

        expansion.toggle("a3"); XCTAssertTrue(expansion.isExpanded("a3"))
        expansion.toggle("a3")
        expansion.noteLatestReply("a3")
        XCTAssertFalse(expansion.isExpanded("a3"), "Folded by the reader before it became the latest")
    }
    /// Saved with the draft, so only the latest choices are kept, never dropping what is being read.
    func testExpansionKeepsTheLatestChoicesAndTheMessageBeingRead() {
        var expansion = MessageExpansion()
        for index in 0..<MessageExpansion.limit { expansion.noteLatestReply("a\(index)") }
        XCTAssertTrue(expansion.isValid)
        expansion.noteLatestReply("b1", reading: ["a0"])
        XCTAssertTrue(expansion.isExpanded("a0")); XCTAssertFalse(expansion.isExpanded("a1")); XCTAssertTrue(expansion.isExpanded("a2"))
        expansion.toggle("a2"); expansion.noteLatestReply("b2")
        XCTAssertFalse(expansion.isExpanded("a0"), "No longer read, it is the oldest")
        XCTAssertTrue(expansion.isExpanded("b2")); XCTAssertTrue(expansion.isValid)

        // Choices made before the saved ones were read win over them.
        var opened = MessageExpansion()
        opened.toggle("a3"); opened.toggle("a3"); opened.restore(expansion)
        XCTAssertFalse(opened.isExpanded("a3")); XCTAssertTrue(opened.isExpanded("b2")); XCTAssertTrue(opened.isValid)
    }
    func testHugeGraphemeAfterOrdinaryPrefixDoesNotEnterPreview() {
        let source = "前缀" + "a" + String(repeating: "\u{301}", count: 12_000) + "尾"
        XCTAssertEqual(MessagePreview.text(source), "前缀")
    }
}
