import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class MessageReaderTests: XCTestCase {
    func testReadingPagesKeepOrdinaryCombiningAndZWJCharactersWhole() {
        for tail in ["e\u{301}尾", "👩🏽‍💻尾", "👨‍👩‍👧‍👦尾", "🇨🇳尾"] {
            let source = String(repeating: "a", count: 8191) + tail
            let ranges = MessageReaderViewController.readingRanges(source)
            let boundaries = Set(source.indices).union([source.endIndex])
            XCTAssertGreaterThan(ranges.count, 1)
            for range in ranges {
                XCTAssertTrue(boundaries.contains(range.lowerBound))
                XCTAssertTrue(boundaries.contains(range.upperBound))
                XCTAssertLessThanOrEqual(source[range].utf8.count, 8192)
            }
            XCTAssertEqual(Array(ranges.map { String(source[$0]) }.joined().utf8), Array(source.utf8))
        }
    }

    func testPathologicalSingleGraphemeIsBoundedAndReassemblesWithoutByteLoss() {
        let cluster = "a" + String(repeating: "\u{301}", count: 12_000)
        XCTAssertEqual(cluster.count, 1)
        let source = "前" + cluster + "后"
        let ranges = MessageReaderViewController.readingRanges(source)
        XCTAssertGreaterThan(ranges.count, 3)
        for range in ranges {
            let data = Data(source.utf8[range])
            XCTAssertLessThanOrEqual(data.count, 8192)
            XCTAssertNotNil(String(data: data, encoding: .utf8))
        }
        XCTAssertEqual(Array(ranges.map { String(source[$0]) }.joined().utf8), Array(source.utf8))
    }

    func testFontChangePreservesSelectionAndVisibleTextAnchor() async throws {
        let source = (0..<180).map { "第\($0)行：阅读正文，字体变化后仍保持当前正在阅读的位置。" }.joined(separator: "\n")
        let message = try ConversationMessage(.object(["id": .string("m"), "content": .string(source)]))
        let controller = makeController(message: message, gateway: ReaderGateway())
        controller.traitOverrides.preferredContentSizeCategory = .large
        controller.updateTraitsIfNeeded()
        let text = try XCTUnwrap(find(controller.view, id: "message.fullContent") as? UITextView)
        await eventually { !(text.text ?? "").isEmpty }
        controller.view.layoutIfNeeded(); text.layoutIfNeeded()
        XCTAssertGreaterThan(text.contentSize.height, text.bounds.height + 500)
        let selection = NSRange(location: 120, length: 8)
        text.selectedRange = selection
        text.setContentOffset(CGPoint(x: 0, y: 450), animated: false)
        let oldFont = try XCTUnwrap(text.attributedText.attribute(.font, at: 20, effectiveRange: nil) as? UIFont)
        let position = try XCTUnwrap(text.closestPosition(to: CGPoint(x: text.textContainerInset.left + 8, y: text.contentOffset.y + text.textContainerInset.top)))
        let anchorOffset = text.offset(from: text.beginningOfDocument, to: position)
        let caretOffset = text.caretRect(for: position).minY - text.contentOffset.y
        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        controller.updateTraitsIfNeeded(); controller.view.updateTraitsIfNeeded()
        await eventually {
            guard let font = text.attributedText?.attribute(.font, at: 20, effectiveRange: nil) as? UIFont else { return false }
            return font.pointSize > oldFont.pointSize
        }
        controller.view.layoutIfNeeded(); text.layoutIfNeeded()
        XCTAssertEqual(text.selectedRange, selection)
        XCTAssertGreaterThan(text.contentOffset.y, 0)
        let newPosition = try XCTUnwrap(text.position(from: text.beginningOfDocument, offset: anchorOffset))
        XCTAssertEqual(text.caretRect(for: newPosition).minY - text.contentOffset.y, caretOffset, accuracy: 3)
    }

    /// Android `CodingCompleteMessagePage`: plain text, no layout toggle, "加载下一部分" and "保存完整消息"
    /// at the bottom and no status once a part was read. A failed part keeps the text and selection
    /// and is read again from the same button; "加载下一部分" adds the next part after the text
    /// without leaving the page being read.
    func testFailedPartKeepsTextAndRetriesFromTheSameButtonAndLoadMoreAppends() async throws {
        let gateway = ReaderGateway()
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(2_700_000)]))
        let controller = makeController(message: message, gateway: gateway)
        XCTAssertNil(controller.navigationItem.rightBarButtonItems, "Nothing in the navigation bar; no 原文/排版 toggle")
        let text = try XCTUnwrap(find(controller.view, id: "message.fullContent") as? UITextView)
        let status = try XCTUnwrap(find(controller.view, id: "message.status") as? UILabel)
        let previous = try XCTUnwrap(button(controller.view, title: "上一页"))
        let next = try XCTUnwrap(button(controller.view, title: "下一页"))
        let load = try XCTUnwrap(find(controller.view, id: "message.loadNext") as? UIButton)
        let save = try XCTUnwrap(find(controller.view, id: "message.save") as? UIButton)
        XCTAssertNil(button(controller.view, title: "复制本页"), "Copying uses the text selection and VoiceOver actions")
        await eventually { text.text == String(repeating: "A", count: 8192) && next.isEnabled }
        XCTAssertTrue(text.isSelectable); XCTAssertFalse(text.isEditable)
        XCTAssertTrue(status.isHidden, "Android shows no status after a part was read")
        XCTAssertEqual(load.configuration?.title, "加载下一部分")
        XCTAssertEqual(save.configuration?.title, "保存完整消息")
        XCTAssertFalse(try XCTUnwrap(next.superview).isHidden, "Two reading pages show the page row")
        XCTAssertEqual(next.accessibilityValue, "阅读页 1/2")
        XCTAssertEqual(text.accessibilityCustomActions?.map(\.name), ["复制本页"], "Only part of the message is loaded")
        next.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(text.text, String(repeating: "B", count: 808))
        let selection = NSRange(location: 10, length: 4)
        text.selectedRange = selection

        await gateway.failNext(index: 1)
        next.sendActions(for: .primaryActionTriggered)
        await eventually { await gateway.requests.contains(1) && next.isEnabled }
        XCTAssertEqual(text.text, String(repeating: "B", count: 808))
        XCTAssertEqual(text.selectedRange, selection)
        XCTAssertEqual(status.text, "加载失败：与电脑的连接中断，请检查网络后重试。")
        XCTAssertFalse(status.isHidden)
        XCTAssertTrue(previous.isEnabled)
        next.sendActions(for: .primaryActionTriggered)
        await eventually { text.text == String(repeating: "C", count: 8192) && next.isEnabled }
        XCTAssertTrue(status.isHidden)
        XCTAssertEqual(next.accessibilityValue, "阅读页 3/4")
        let forward = await gateway.requests
        XCTAssertEqual(forward, [0, 1, 1])

        load.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(load.configuration?.title, "正在加载")
        XCTAssertFalse(load.isEnabled)
        await eventually { await gateway.requests.count == 4 && load.isEnabled }
        XCTAssertEqual(text.text, String(repeating: "C", count: 8192), "The page being read stays")
        XCTAssertEqual(next.accessibilityValue, "阅读页 3/6")
        XCTAssertEqual(load.configuration?.title, "加载下一部分")
    }

    /// Within the reading budget, reading on drops the earliest part; 上一页 on the first page reads
    /// it again (retrying from 上一页 after a failure) and drops the last part instead.
    func testReadingBudgetDropsEarliestPartAndPreviousPageReadsItAgain() async throws {
        let gateway = ReaderGateway()
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(2_700_000)]))
        let controller = makeController(message: message, gateway: gateway, budget: 20_000)
        let text = try XCTUnwrap(find(controller.view, id: "message.fullContent") as? UITextView)
        let previous = try XCTUnwrap(button(controller.view, title: "上一页"))
        let next = try XCTUnwrap(button(controller.view, title: "下一页"))
        let load = try XCTUnwrap(find(controller.view, id: "message.loadNext") as? UIButton)
        await eventually { text.text == String(repeating: "A", count: 8192) && load.isEnabled }
        load.sendActions(for: .primaryActionTriggered)
        await eventually { await gateway.requests.count == 2 && load.isEnabled }
        XCTAssertEqual(next.accessibilityValue, "阅读页 1/4")
        XCTAssertFalse(previous.isEnabled)
        // Part 2 does not fit with parts 0 and 1: part 0, which is being read, is dropped and the new part opens.
        load.sendActions(for: .primaryActionTriggered)
        await eventually { await gateway.requests.count == 3 && load.isEnabled }
        XCTAssertEqual(text.text, String(repeating: "C", count: 8192))
        XCTAssertEqual(next.accessibilityValue, "阅读页 3/4")
        previous.sendActions(for: .primaryActionTriggered); previous.sendActions(for: .primaryActionTriggered)
        XCTAssertEqual(next.accessibilityValue, "阅读页 1/4")
        XCTAssertTrue(previous.isEnabled, "The dropped part can be read again")

        await gateway.failNext(index: 0)
        previous.sendActions(for: .primaryActionTriggered)
        await eventually { await gateway.requests.count == 4 && previous.isEnabled }
        XCTAssertEqual(text.text, String(repeating: "C", count: 8192))
        previous.sendActions(for: .primaryActionTriggered)
        await eventually { text.text == String(repeating: "B", count: 808) && previous.isEnabled }
        XCTAssertEqual(next.accessibilityValue, "阅读页 2/4", "Part 0's last page; part 2 was dropped")
        let requests = await gateway.requests
        XCTAssertEqual(requests, [0, 1, 2, 0, 0])
        XCTAssertEqual(load.configuration?.title, "加载下一部分")
    }

    /// Android: when the host says the message changed, the page asks the conversation for the
    /// latest version and starts again from its first part; without that it says to reload.
    func testChangedMessageAsksForTheLatestVersionAndRestarts() async throws {
        let gateway = ReaderGateway()
        await gateway.setVersion("new")
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(2_700_000)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message)
        let controller = MessageReaderViewController(reader: reader)
        var changes = 0
        controller.contentChanged = { changes += 1 }
        controller.loadViewIfNeeded()
        let status = try XCTUnwrap(find(controller.view, id: "message.status") as? UILabel)
        let load = try XCTUnwrap(find(controller.view, id: "message.loadNext") as? UIButton)
        await eventually { status.text == "消息内容已更新，正在获取最新内容。" }
        XCTAssertEqual(changes, 1)
        XCTAssertEqual(load.configuration?.title, "重新加载正文")

        let latest = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("new"), "contentUtf8ByteCount": .int(2_700_000)]))
        controller.restart(reader: MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: latest),
                           requiresConnection: true)
        let text = try XCTUnwrap(find(controller.view, id: "message.fullContent") as? UITextView)
        await eventually { text.text == String(repeating: "A", count: 8192) }
        XCTAssertTrue(status.isHidden)

        let unowned = MessageReaderViewController(reader: MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message))
        unowned.loadViewIfNeeded()
        let unownedStatus = try XCTUnwrap(find(unowned.view, id: "message.status") as? UILabel)
        await eventually { unownedStatus.text == "加载失败：消息内容已更新，请重新加载。" }
    }

    func testOfflineHostPreviewWaitsForConnectionAndAnnouncesTarget() async throws {
        let gateway = ReaderGateway()
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(2_700_000)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message)
        let controller = MessageReaderViewController(reader: reader, requiresConnection: true, isCurrent: { false })
        controller.loadViewIfNeeded()
        XCTAssertEqual(controller.title, "完整消息")
        let status = try XCTUnwrap(find(controller.view, id: "message.status") as? UILabel)
        XCTAssertEqual(status.text, "目标尚未连接")
        XCTAssertFalse(try XCTUnwrap(button(controller.view, title: "保存完整消息")).isEnabled)
        let retry = try XCTUnwrap(button(controller.view, title: "重新加载正文"))
        XCTAssertFalse(retry.isEnabled)
        XCTAssertTrue(try XCTUnwrap(button(controller.view, title: "下一页")?.superview).isHidden, "No page row before any text")
        try await Task.sleep(for: .milliseconds(20))
        let requests = await gateway.requests
        XCTAssertTrue(requests.isEmpty, "Nothing is read from a target that is not connected")
    }

    /// A short message read whole: one page, so no page row and no "加载下一部分"; copying offers the
    /// whole text.
    func testShortWholeMessageHasNoPagingOrLoadButtonAndCopiesWholeText() async throws {
        let message = try ConversationMessage(.object(["id": .string("m"), "content": .string("短消息正文")]))
        let controller = makeController(message: message, gateway: ReaderGateway())
        let text = try XCTUnwrap(find(controller.view, id: "message.fullContent") as? UITextView)
        await eventually { text.text == "短消息正文" }
        XCTAssertTrue(try XCTUnwrap(find(controller.view, id: "message.loadNext")).isHidden)
        XCTAssertTrue(try XCTUnwrap(button(controller.view, title: "下一页")?.superview).isHidden)
        XCTAssertTrue(try XCTUnwrap(find(controller.view, id: "message.save") as? UIButton).isEnabled)
        XCTAssertEqual(text.accessibilityCustomActions?.map(\.name), ["复制全文"])
    }

    /// Android `saveErrorText`: host failures as everywhere, local write failures explained.
    func testSaveErrorsMatchAndroid() {
        XCTAssertEqual(MessageReaderViewController.saveErrorText(TransportError.remote("message_content_changed")), "消息内容已更新，请重新加载。")
        XCTAssertEqual(MessageReaderViewController.saveErrorText(CocoaError(.fileWriteNoPermission)), "写入文件时出错，请换个位置重试。")
    }

    /// The reading model on its own: whole-message copy, reading position across added parts.
    func testReaderPagesKeepPositionAndOfferWholeTextOnlyWhenComplete() {
        typealias Page = MessageContentReader.Page
        var pages = MessageReaderPages()
        XCTAssertTrue(pages.isEmpty); XCTAssertEqual(pages.nextPart, 0); XCTAssertNil(pages.previousPart)
        pages.append(Page(text: String(repeating: "甲", count: 3000), index: 0, complete: false, isFullText: false), show: true)
        XCTAssertEqual(pages.pageCount, 2)
        XCTAssertNil(pages.wholeText)
        XCTAssertTrue(pages.turn(by: 1)); XCTAssertFalse(pages.turn(by: 1))
        pages.append(Page(text: "尾", index: 1, complete: true, isFullText: false), show: false)
        XCTAssertEqual(pages.location, MessageReaderPages.Location(part: 0, page: 1), "Adding a part keeps the page being read")
        XCTAssertNil(pages.nextPart)
        XCTAssertEqual(pages.wholeText, String(repeating: "甲", count: 3000) + "尾")
        // A part that does not follow the loaded ones starts over.
        pages.append(Page(text: "新", index: 5, complete: false, isFullText: false), show: false)
        XCTAssertEqual(pages.pageCount, 1); XCTAssertEqual(pages.location, MessageReaderPages.Location(part: 5, page: 0)); XCTAssertEqual(pages.previousPart, 4)
        XCTAssertEqual(pages.page, "新")
    }

    func testSaveFullMessageStreamsEveryCheckedChunkToProtectedFile() async throws {
        let parts = [String(repeating: "甲", count: 1000), String(repeating: "B", count: 2000), "尾部"]
        let total = Int64(parts.reduce(0) { $0 + $1.utf8.count })
        let gateway = ExportGateway(parts: parts)
        let message = try ConversationMessage(.object(["id": .string("m"), "contentTruncated": .bool(true), "contentVersion": .string("v"), "contentUtf8ByteCount": .int(total)]))
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .office), session: "s", message: message)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("export-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("MyCodex-message.txt")
        try await reader.export(to: url)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), parts.joined())
        await gateway.corruptSecondChunk()
        do { try await reader.export(to: directory.appendingPathComponent("second.txt")); XCTFail("A changed message must not be saved") }
        catch { XCTAssertEqual(error as? TransportError, .remote("message_content_changed")) }
    }

    private func makeController(message: ConversationMessage, gateway: ReaderGateway, budget: Int? = nil) -> MessageReaderViewController {
        let reader = MessageContentReader(repository: ConversationRepository(gateway: gateway, mode: .coding), session: "s", message: message)
        let controller = MessageReaderViewController(reader: reader, title: "合成阅读内容")
        if let budget { controller.textBudget = budget }
        controller.loadViewIfNeeded()
        controller.view.frame = CGRect(x: 0, y: 0, width: 390, height: 740)
        controller.view.layoutIfNeeded()
        return controller
    }
    private func find(_ view: UIView, id: String) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        return view.subviews.lazy.compactMap { self.find($0, id: id) }.first
    }
    private func button(_ view: UIView, title: String) -> UIButton? {
        if let button = view as? UIButton, (button.configuration?.title ?? button.title(for: .normal)) == title { return button }
        return view.subviews.lazy.compactMap { self.button($0, title: title) }.first
    }
    private func eventually(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Reader did not reach expected state", file: file, line: line)
    }
}

private actor ReaderGateway: RemoteGateway {
    private var failIndex: Int?
    private var version = "v"
    private(set) var requests: [Int] = []
    func failNext(index: Int) { failIndex = index }
    func setVersion(_ value: String) { version = value }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.message.contentChunks.v1")])]))
        }
        guard command.type == "coding.message.content.read" else { throw TransportError.remote("unsupported_command") }
        let index = Int(command.payload["cursor"].stringValue ?? "0") ?? 0
        requests.append(index)
        if failIndex == index { failIndex = nil; throw TransportError.network }
        let prefix = index == 0 ? "A" : "C", suffix = index == 0 ? "B" : "D"
        let content = String(repeating: prefix, count: 8192) + String(repeating: suffix, count: 808)
        return RemoteEvent(eventType: "coding.message.content.result", payload: .object([
            "sessionId": command.payload["sessionId"], "messageId": command.payload["messageId"], "contentVersion": .string(version),
            "text": .string(content), "loadedUtf8Bytes": .int(Int64(index + 1) * 9000), "totalUtf8Bytes": .int(2_700_000),
            "complete": .bool(false), "nextCursor": .string(String(index + 1))]))
    }
}

private actor ExportGateway: RemoteGateway {
    let parts: [String]
    private var corrupt = false
    init(parts: [String]) { self.parts = parts }
    func corruptSecondChunk() { corrupt = true }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.message.contentChunks.v1")])]))
        }
        guard command.type == "office.message.content.read" else { throw TransportError.remote("unsupported_command") }
        let index = Int(command.payload["cursor"].stringValue ?? "0") ?? 0
        let total = parts.reduce(0) { $0 + $1.utf8.count }
        var loaded = parts.prefix(index + 1).reduce(0) { $0 + $1.utf8.count }
        if corrupt && index == 1 { loaded += 1 }
        let complete = index == parts.count - 1
        var payload: [String: JSONValue] = ["sessionId": command.payload["sessionId"], "messageId": command.payload["messageId"], "contentVersion": .string("v"),
            "text": .string(parts[index]), "loadedUtf8Bytes": .int(Int64(loaded)), "totalUtf8Bytes": .int(Int64(total)), "complete": .bool(complete)]
        if !complete { payload["nextCursor"] = .string(String(index + 1)) }
        return RemoteEvent(eventType: "office.message.content.result", payload: .object(payload))
    }
}
