import Darwin
import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class PerformanceTests: XCTestCase {
    func testTenThousandMessagesKeepBoundedWindowAndRecordMergeLatency() throws {
        var window = MessageWindow()
        var milliseconds: [Double] = []
        let baseline = try residentBytes()
        var sampledPeak = baseline
        let body = String(repeating: "中文消息与代码 let value = 42。", count: 12)
        for pageNumber in 0..<100 {
            let messages: [JSONValue] = (0..<100).map { offset in
                .object(["id": .string("m-\(pageNumber * 100 + offset)"), "role": .string("assistant"), "content": .string("第 \(pageNumber * 100 + offset) 条：" + body)])
            }
            let page = try MessagePage(.object(["messages": .array(messages), "historyRevision": .string("stable"),
                "hasOlder": .bool(pageNumber > 0), "olderCursor": .string("page-\(pageNumber)"), "tailConnected": .bool(true)]))
            let started = ContinuousClock.now
            try window.merge(page, direction: pageNumber == 0 ? .replace : .newer)
            milliseconds.append(elapsedMilliseconds(since: started))
            sampledPeak = max(sampledPeak, try residentBytes())
            XCTAssertLessThanOrEqual(window.pages.count, 5)
            XCTAssertLessThanOrEqual(window.visibleMessages.count, MessageWindow.maximumMessages)
            XCTAssertLessThanOrEqual(window.visibleMessages.reduce(0) { $0 + $1.content.utf8.count }, MessageWindow.maximumBytes)
        }
        XCTAssertEqual(window.visibleMessages.first?.id, "m-9500")
        XCTAssertEqual(window.visibleMessages.last?.id, "m-9999")
        XCTAssertEqual(window.visibleMessages.count, 500)
        attachReport(name: "10k-message-window", fields: [
            "operation": "100 host pages × 100 messages; latency is MessageWindow.merge only, excluding fixture creation and UIKit",
            "samples": milliseconds.count, "p50Milliseconds": percentile(milliseconds, 0.50),
            "p95Milliseconds": percentile(milliseconds, 0.95), "maxMilliseconds": milliseconds.max() ?? 0,
            "baselineResidentBytes": baseline, "sampledPeakResidentBytes": sampledPeak,
            "sampledResidentGrowthBytes": sampledPeak - baseline, "retainedMessages": window.visibleMessages.count,
            "memoryScope": "Whole test process resident memory sampled after each merge; excludes neither XCTest nor fixture overhead and is not an allocation high-water trace"
        ])
    }

    func testTwoHundredKiBMarkdownAndBoundedTextKitPagesRecordCost() async throws {
        let fragment = "# 中文代码阅读\n\n正文包含 **重点**、组合字符 e\u{301} 与 👩🏽‍💻，需要保留文字与代码。"
            + String(repeating: "普通中文说明与 English words，用于验证长段落换行和阅读窗口。", count: 20)
            + "\n\n```swift\nlet greeting = \"你好，UIKit\"\nfor index in 0..<20 { print(index, greeting) }\n```\n\n"
        let source = String(repeating: fragment, count: (200 * 1024 + fragment.utf8.count - 1) / fragment.utf8.count)
        let baseline = try residentBytes()
        let started = ContinuousClock.now
        let document = await MarkdownRenderer().parse(source)
        let parseMilliseconds = elapsedMilliseconds(since: started)
        XCTAssertFalse(document.isPlainTextFallback)
        let ranges = MessageReaderViewController.readingRanges(document.text)
        XCTAssertGreaterThan(ranges.count, 1)
        var layoutMilliseconds: [Double] = []
        var sampledPeak = max(baseline, try residentBytes())
        for range in ranges {
            let text = String(document.text[range])
            XCTAssertLessThanOrEqual(text.utf8.count, 8192)
            let nsRange = NSRange(range, in: document.text)
            let spans = document.spans.compactMap { span -> MarkdownDocument.Span? in
                let start = max(span.range.lowerBound, nsRange.location)
                let end = min(span.range.upperBound, nsRange.location + nsRange.length)
                guard end > start else { return nil }
                return .init(range: (start - nsRange.location)..<(end - nsRange.location), style: span.style, link: span.link)
            }
            let page = MarkdownDocument(text: text, spans: spans, isPlainTextFallback: false)
            let layoutStarted = ContinuousClock.now
            autoreleasepool {
                let attributed = MarkdownRenderer.attributedString(page, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large))
                let storage = NSTextStorage(attributedString: attributed)
                let layout = NSLayoutManager()
                let container = NSTextContainer(size: CGSize(width: 343, height: CGFloat.greatestFiniteMagnitude))
                container.lineFragmentPadding = 0
                storage.addLayoutManager(layout); layout.addTextContainer(container)
                layout.ensureLayout(for: container)
                XCTAssertEqual(layout.glyphRange(for: container).length, layout.numberOfGlyphs)
                XCTAssertGreaterThan(layout.numberOfGlyphs, 0)
                if let resident = try? residentBytes() { sampledPeak = max(sampledPeak, resident) }
            }
            layoutMilliseconds.append(elapsedMilliseconds(since: layoutStarted))
        }
        XCTAssertEqual(ranges.map { String(document.text[$0]) }.joined(), document.text)
        attachReport(name: "200KiB-markdown-reading", fields: [
            "sourceUtf8Bytes": source.utf8.count, "renderedUtf8Bytes": document.text.utf8.count,
            "markdownParseMilliseconds": parseMilliseconds, "nativeReadingPages": ranges.count,
            "pageAttributeAndTextKitLayoutP50Milliseconds": percentile(layoutMilliseconds, 0.50),
            "pageAttributeAndTextKitLayoutP95Milliseconds": percentile(layoutMilliseconds, 0.95),
            "pageAttributeAndTextKitLayoutMaxMilliseconds": layoutMilliseconds.max() ?? 0,
            "baselineResidentBytes": baseline, "sampledPeakResidentBytes": sampledPeak,
            "sampledResidentGrowthBytes": sampledPeak - baseline,
            "scope": "Foundation Markdown parsing plus <=8KiB attributed TextKit page layout at 343pt / Large; not scrolling frame time, VoiceOver latency, or end-to-end UIViewController layout P95",
            "memoryScope": "Whole test process resident samples; sampler may miss short allocation spikes"
        ])
    }

    private func elapsedMilliseconds(since start: ContinuousClock.Instant) -> Double {
        let value = start.duration(to: .now).components
        return Double(value.seconds) * 1000 + Double(value.attoseconds) / 1e15
    }
    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted()
        guard !sorted.isEmpty else { return 0 }
        return sorted[max(0, min(sorted.count - 1, Int(ceil(Double(sorted.count) * fraction)) - 1))]
    }
    private func residentBytes() throws -> UInt64 {
        var info = mach_task_basic_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info_data_t>.size / MemoryLayout<integer_t>.size)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        guard status == KERN_SUCCESS else { throw NSError(domain: "MyCodex.PerformanceMeasurement", code: Int(status)) }
        return UInt64(info.resident_size)
    }
    private func attachReport(name: String, fields: [String: Any]) {
        var report = fields
        #if DEBUG
        report["configuration"] = "Debug"
        #else
        report["configuration"] = "Release"
        #endif
        report["os"] = ProcessInfo.processInfo.operatingSystemVersionString
        report["thresholdPolicy"] = "Measured evidence only; no unsupported absolute performance threshold"
        do {
            let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        } catch { XCTFail("Unable to attach performance measurements: \(error)") }
    }
}
