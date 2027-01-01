import CoreFoundation
import UIKit
import XCTest
@testable import MyCodex

/// Measures the actual controller, diffable data source and self-sizing UIKit cells.
/// The synthetic host prepares its page before measurement; network latency is excluded.
@MainActor
final class ConversationPerformanceTests: XCTestCase {
    private let warmupCount = 5
    private let sampleCount = 40

    func testVisibleMessageUpdatesMeetMainRunLoopBusyBudget() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let probe = ConversationRunLoopProbe()
        defer { probe.invalidate() }
        var warmups: [ConversationTiming] = [], samples: [ConversationTiming] = []
        defer { report("conversation-visible-update", fixture: fixture, warmups: warmups, samples: samples,
                       budget: 16, metric: "largestMainRunLoopBusySegmentMilliseconds") }
        try await position(fixture, at: "m-1040")
        for iteration in 0..<(warmupCount + sampleCount) {
            let anchor = try currentAnchor(fixture)
            let version = String(format: "%03d", iteration + 1)
            let page = Self.page(start: 1000, changedID: anchor.id, version: version)
            let expected = ReadableMarkdown.display(Self.body(id: Int(anchor.id.dropFirst(2))!, version: version), assistant: true, enabled: true)
            let timing = try await measure(fixture, probe: probe, page: page, direction: .replace,
                                           anchor: anchor, count: 100, firstID: "m-1000", expectedBody: expected)
            if iteration < warmupCount { warmups.append(timing) } else { samples.append(timing) }
        }
        XCTAssertEqual(samples.count, sampleCount)
        XCTAssertLessThanOrEqual(percentile(samples.map(\.maximumBusyMilliseconds), 0.95), 16,
                                "Q23: P95 of the measured update's busiest main-run-loop segment must stay within 16 ms. See all raw samples in the JSON attachment.")
    }

    func testOlderPageLayoutAndAnchorRecoveryMeetWallBudget() async throws {
        let fixture = try await makeFixture()
        defer { fixture.close() }
        let probe = ConversationRunLoopProbe()
        defer { probe.invalidate() }
        var warmups: [ConversationTiming] = [], samples: [ConversationTiming] = []
        defer { report("conversation-older-page-anchor", fixture: fixture, warmups: warmups, samples: samples,
                       budget: 100, metric: "responseReleaseToStableVisibleLayoutMilliseconds") }
        for iteration in 0..<(warmupCount + sampleCount) {
            // Reset outside the measured region so every sample inserts a real, new 100-row page.
            await fixture.gateway.useImmediate(Self.page(start: 1000))
            await fixture.state.refresh()
            try await position(fixture, at: "m-1040")
            let anchor = try currentAnchor(fixture)
            let timing = try await measure(fixture, probe: probe, page: Self.page(start: 900), direction: .older,
                                           anchor: anchor, count: 200, firstID: "m-900", expectedBody: nil)
            if iteration < warmupCount { warmups.append(timing) } else { samples.append(timing) }
        }
        XCTAssertEqual(samples.count, sampleCount)
        XCTAssertLessThanOrEqual(percentile(samples.map(\.wallMilliseconds), 0.95), 100,
                                "Q23: locally ready page insertion, layout and stable visible anchor must reach P95 <= 100 ms. No outliers are removed.")
    }

    private func measure(_ fixture: ConversationPerformanceFixture, probe: ConversationRunLoopProbe,
                         page: JSONValue, direction: MessageWindow.Direction, anchor: ConversationVisualAnchor,
                         count: Int, firstID: String, expectedBody: String?) async throws -> ConversationTiming {
        try await fixture.gateway.arm(page)
        let refresh = Task { await fixture.state.refresh(direction: direction) }
        do {
            let deadline = ContinuousClock.now.advanced(by: .seconds(3))
            while !(await fixture.gateway.isWaiting) {
                guard ContinuousClock.now < deadline else { throw TransportError.timeout }
                try await Task.sleep(for: .milliseconds(1))
            }
            let start = ContinuousClock.now
            probe.begin()
            await fixture.gateway.release()
            await refresh.value
            try await waitForVisibleLayout(fixture, probe: probe, anchor: anchor,
                                           count: count, firstID: firstID, expectedBody: expectedBody)
            let segments = probe.finish()
            return ConversationTiming(wallMilliseconds: milliseconds(start.duration(to: .now)), busySegments: segments)
        } catch {
            _ = probe.finish()
            refresh.cancel(); await fixture.gateway.cancelPending(); await refresh.value
            XCTFail("Real conversation refresh did not reach a stable visible layout: \(error); state: \(fixture.state.errorText ?? "none")")
            throw error
        }
    }

    /// The texts a message row shows (its body is a label).
    private func bodies(_ view: UIView) -> [String] {
        descendants(view).compactMap { ($0 as? UILabel)?.text ?? ($0 as? UITextView)?.text }
    }

    /// The message rows, without the list's 加载更早消息 / 加载更新消息 rows.
    private func messageIDs(_ fixture: ConversationPerformanceFixture) -> [String] {
        fixture.source.snapshot().itemIdentifiers.filter { !$0.hasPrefix("\u{1}") }
    }

    private func waitForVisibleLayout(_ fixture: ConversationPerformanceFixture, probe: ConversationRunLoopProbe,
                                      anchor: ConversationVisualAnchor, count: Int, firstID: String,
                                      expectedBody: String?) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        var candidateWait: UInt64?
        var observedPositions: [CGFloat] = []
        while ContinuousClock.now < deadline {
            fixture.layout()
            let index = fixture.source.indexPath(for: anchor.id)
            let cell = index.flatMap { fixture.collection.cellForItem(at: $0) }
            let frame = index.flatMap { fixture.collection.layoutAttributesForItem(at: $0)?.frame }
            let correctBody = expectedBody == nil || cell.map { view in
                bodies(view).contains(expectedBody!)
            } == true
            let position = frame.map { $0.minY - fixture.collection.contentOffset.y }
            if let position, observedPositions.last != position {
                observedPositions.append(position)
                if observedPositions.count > 16 { observedPositions.removeFirst() }
            }
            let valid = !fixture.state.loading && fixture.state.errorText == nil
                && fixture.collection.numberOfSections == 1 && messageIDs(fixture).count == count
                && messageIDs(fixture).first == firstID
                && index.map { fixture.collection.indexPathsForVisibleItems.contains($0) } == true
                && position.map { abs($0 - anchor.screenY) <= 3 } == true && correctBody
            if valid {
                // Observe again after the main run loop has actually reached beforeWaiting.
                // This catches a queued diffable completion or a later self-sizing adjustment.
                if let candidateWait, probe.completedWaits > candidateWait { return }
                if candidateWait == nil { candidateWait = probe.completedWaits }
            } else { candidateWait = nil }
            try await Task.sleep(for: .milliseconds(1))
        }
        let index = fixture.source.indexPath(for: anchor.id)
        let frame = index.flatMap { fixture.collection.layoutAttributesForItem(at: $0)?.frame }
        let cell = index.flatMap { fixture.collection.cellForItem(at: $0) }
        let bodies = cell.map(bodies) ?? []
        let visibleIDs = fixture.collection.indexPathsForVisibleItems.sorted().compactMap { fixture.source.itemIdentifier(for: $0) }
        let actualCount = messageIDs(fixture).count
        let actualFirst = messageIDs(fixture).first
        let position = frame.map { $0.minY - fixture.collection.contentOffset.y }
        let requests = await fixture.gateway.requests
        let diagnostic: [String: Any] = [
            "expectedCount": count, "actualCount": actualCount, "expectedFirstID": firstID, "actualFirstID": actualFirst ?? "nil",
            "anchorID": anchor.id, "expectedRelativeY": anchor.screenY, "actualRelativeY": position.map { Double($0) as Any } ?? NSNull(),
            "targetIndex": index.map { $0.item as Any } ?? NSNull(), "targetFrame": frame.map { String(describing: $0) } ?? "nil",
            "contentOffset": String(describing: fixture.collection.contentOffset), "visibleIDs": visibleIDs,
            "recentDistinctRelativePositions": observedPositions, "anchorVisible": index.map { fixture.collection.indexPathsForVisibleItems.contains($0) } == true,
            "bodyMatches": expectedBody.map { bodies.contains($0) } ?? true, "actualCellBodies": bodies,
            "collectionHidden": fixture.collection.isHidden, "collectionFrame": String(describing: fixture.collection.frame),
            "loading": fixture.state.loading, "stateError": fixture.state.errorText ?? "none", "completedRunLoopWaits": probe.completedWaits,
            "messageRequests": requests]
        if let data = try? JSONSerialization.data(withJSONObject: diagnostic, options: [.prettyPrinted, .sortedKeys]) {
            let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            attachment.name = "conversation-layout-timeout-observations"; attachment.lifetime = .keepAlways; add(attachment)
        } else { XCTFail("Could not encode layout timeout diagnostic") }
        throw TransportError.timeout
    }

    private func position(_ fixture: ConversationPerformanceFixture, at id: String) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(3))
        while fixture.source.indexPath(for: id) == nil || fixture.state.loading {
            guard ContinuousClock.now < deadline else { throw TransportError.timeout }
            fixture.layout(); try await Task.sleep(for: .milliseconds(1))
        }
        let index = try XCTUnwrap(fixture.source.indexPath(for: id))
        fixture.collection.scrollToItem(at: index, at: .top, animated: false)
        // Warm the real self-sizing cells before taking a baseline, outside the sample interval.
        for _ in 0..<3 { fixture.layout(); try await Task.sleep(for: .milliseconds(1)) }
        fixture.controller.scrollViewWillBeginDragging(fixture.collection)
    }

    private func currentAnchor(_ fixture: ConversationPerformanceFixture) throws -> ConversationVisualAnchor {
        fixture.layout()
        fixture.controller.scrollViewWillBeginDragging(fixture.collection)
        let id = try XCTUnwrap(fixture.state.readingAnchor)
        let index = try XCTUnwrap(fixture.source.indexPath(for: id))
        let frame = try XCTUnwrap(fixture.collection.layoutAttributesForItem(at: index)).frame
        return ConversationVisualAnchor(id: id, screenY: frame.minY - fixture.collection.contentOffset.y)
    }

    private func makeFixture() async throws -> ConversationPerformanceFixture {
        let gateway = ConversationPerformanceGateway(initialPage: Self.page(start: 1000))
        let suite = "com.mycodex.mobile.conversation-performance." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let session = try Conversation(.object(["id": .string("performance-session"), "workspaceId": .string("fixture")]))
        let state = ConversationState(repository: ConversationRepository(gateway: gateway, mode: .coding), conversation: session,
            mode: .coding, binding: BindingID(tenantId: UUID().uuidString, hostId: UUID().uuidString, deviceId: UUID().uuidString),
            drafts: DraftStore(files: MemoryDraftFiles()), preferences: LocalPreferences(defaults: defaults), isCurrent: { true })
        await state.start()
        let controller = ConversationViewController(state: state)
        controller.traitOverrides.preferredContentSizeCategory = .large
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let previous = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 375, height: 812); window.overrideUserInterfaceStyle = .light
        window.rootViewController = controller; window.makeKeyAndVisible()
        controller.loadViewIfNeeded(); controller.view.frame = window.bounds; controller.view.layoutIfNeeded()
        let collection = try XCTUnwrap(descendants(controller.view).first { $0.accessibilityIdentifier == "conversation.messages" } as? UICollectionView)
        let source = try XCTUnwrap(collection.dataSource as? UICollectionViewDiffableDataSource<Int, String>)
        return ConversationPerformanceFixture(controller: controller, state: state, collection: collection, source: source,
            gateway: gateway, window: window, previousWindow: previous, defaults: defaults, suite: suite)
    }

    private static func page(start: Int, changedID: String? = nil, version: String = "000") -> JSONValue {
        .object(["messages": .array((start..<(start + 100)).map { id in
            .object(["id": .string("m-\(id)"), "role": .string("assistant"),
                     "content": .string(body(id: id, version: changedID == "m-\(id)" ? version : "000"))])
        }), "generating": .bool(false), "historyRevision": .string("stable"), "hasOlder": .bool(true),
            "olderCursor": .string("before-\(start)"), "hasNewer": .bool(false), "tailConnected": .bool(true)])
    }
    private static func body(id: Int, version: String) -> String {
        let prefix = "消息 \(id) · 更新 \(version)\n"
        switch id % 3 {
        case 0: return prefix + String(repeating: "这是合成项目的常见中文说明，消息更新时保留历史阅读位置。", count: 4)
        case 1: return prefix + "```swift\nstruct Example {\n    let value: Int\n    func describe() -> String {\n        \"value: \\(value)\"\n    }\n}\n```"
        default: return prefix + "Build completed.\nTests: 12 passed, 0 failed.\n检查组合字符 e\u{301}、中文与 👩🏽‍💻。\n下一步：核对结果并保留当前选区。"
        }
    }
    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    private func milliseconds(_ value: Duration) -> Double {
        let parts = value.components; return Double(parts.seconds) * 1_000 + Double(parts.attoseconds) / 1e15
    }
    private func percentile(_ values: [Double], _ fraction: Double) -> Double {
        let sorted = values.sorted(); guard !sorted.isEmpty else { return 0 }
        return sorted[min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * fraction)) - 1))]
    }
    private func report(_ name: String, fixture: ConversationPerformanceFixture, warmups: [ConversationTiming],
                        samples: [ConversationTiming], budget: Double, metric: String) {
        #if DEBUG
        let configuration = "Debug"
        #else
        let configuration = "Release"
        #endif
        let workload = name == "conversation-visible-update"
            ? "100 resident messages; one visible message receives an equal-length three-digit revision change. Mixed Chinese prose, Swift code and output text; Large Dynamic Type."
            : "100 resident messages plus a genuinely prepended 100-message older page; original stable ID and viewport-relative offset must remain visible. Mixed prose/code; Large Dynamic Type. Each sample resets outside measurement."
        let fields: [String: Any] = ["name": name, "os": ProcessInfo.processInfo.operatingSystemVersionString,
            "configuration": configuration, "viewportWidth": fixture.collection.bounds.width, "workload": workload,
            "fontCategory": fixture.controller.traitCollection.preferredContentSizeCategory.rawValue,
            "warmupCount": warmups.count, "sampleCount": samples.count, "expectedSampleCount": sampleCount,
            "warmups": warmups.map(\.json), "samples": samples.map(\.json), "budgetMilliseconds": budget, "budgetMetric": metric,
            "busyP50Milliseconds": percentile(samples.map(\.maximumBusyMilliseconds), 0.50),
            "busyP95Milliseconds": percentile(samples.map(\.maximumBusyMilliseconds), 0.95),
            "wallP50Milliseconds": percentile(samples.map(\.wallMilliseconds), 0.50),
            "wallP95Milliseconds": percentile(samples.map(\.wallMilliseconds), 0.95),
            "scope": "Prepared synthetic response release through real Repository/State/UICollectionView diffable update, visible message label and self-sizing layout; stable ID viewport offset checked again after a main-run-loop wait. No network time or fixture construction inside samples.",
            "busyScope": "Largest wall-time busy interval of the main run loop during each update, including first/last partial intervals, UIKit/TextKit, test observations and other main callbacks. A conservative upper bound, not isolated VC CPU time or display/GPU presentation time.",
            "wallScope": "Includes actor dispatch and 1 ms observation-timer cadence; no timer-wait time is counted as main-run-loop busy. Simulator host load and Debug overhead remain. No samples or outliers removed."]
        do {
            let attachment = XCTAttachment(data: try JSONSerialization.data(withJSONObject: fields, options: [.prettyPrinted, .sortedKeys]), uniformTypeIdentifier: "public.json")
            attachment.name = name; attachment.lifetime = .keepAlways; add(attachment)
        } catch { XCTFail("Could not attach UIKit performance evidence: \(error)") }
    }
}

private struct ConversationVisualAnchor { let id: String; let screenY: CGFloat }
private struct ConversationTiming {
    let wallMilliseconds: Double
    let busySegments: [Double]
    var maximumBusyMilliseconds: Double { busySegments.max() ?? 0 }
    var json: [String: Any] { ["wallMilliseconds": wallMilliseconds, "maximumBusyMilliseconds": maximumBusyMilliseconds, "busySegmentsMilliseconds": busySegments] }
}

@MainActor
private final class ConversationRunLoopProbe {
    private var observers: [CFRunLoopObserver] = []
    private var active = false
    private var started: ContinuousClock.Instant?
    private var segments: [Double] = []
    private(set) var completedWaits: UInt64 = 0
    init() {
        // Start before other wake observers; stop after beforeWaiting observers, including
        // UIKit/Core Animation transaction commits. An order-0 end observer could miss them.
        for (activities, order) in [(CFRunLoopActivity.entry.rawValue | CFRunLoopActivity.afterWaiting.rawValue, Int.min),
                                    (CFRunLoopActivity.beforeWaiting.rawValue | CFRunLoopActivity.exit.rawValue, Int.max)] {
            if let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, order, { [weak self] _, activity in
                MainActor.assumeIsolated { self?.observe(activity) }
            }) {
                observers.append(observer)
                CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
            }
        }
    }
    func begin() { segments = []; active = true; started = .now }
    func finish() -> [Double] { closeSegment(); active = false; return segments }
    func invalidate() {
        for observer in observers { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes); CFRunLoopObserverInvalidate(observer) }
        observers = []
    }
    private func observe(_ activity: CFRunLoopActivity) {
        if activity == .beforeWaiting { completedWaits &+= 1 }
        guard active else { return }
        if activity == .afterWaiting || activity == .entry { if started == nil { started = .now } }
        else {
            closeSegment()
            // A nested run loop's exit resumes outer-loop processing without afterWaiting.
            if activity == .exit { started = .now }
        }
    }
    private func closeSegment() {
        guard active, let started else { return }
        let duration = started.duration(to: .now).components
        segments.append(Double(duration.seconds) * 1_000 + Double(duration.attoseconds) / 1e15)
        self.started = nil
    }
}

@MainActor
private struct ConversationPerformanceFixture {
    let controller: ConversationViewController
    let state: ConversationState
    let collection: UICollectionView
    let source: UICollectionViewDiffableDataSource<Int, String>
    let gateway: ConversationPerformanceGateway
    let window: UIWindow
    let previousWindow: UIWindow?
    let defaults: UserDefaults
    let suite: String
    func layout() { window.layoutIfNeeded(); controller.view.layoutIfNeeded(); collection.layoutIfNeeded() }
    func close() {
        state.stopObserving(); window.isHidden = true; window.rootViewController = nil
        previousWindow?.makeKeyAndVisible(); defaults.removePersistentDomain(forName: suite)
        Task { await gateway.cancelPending() }
    }
}

private actor ConversationPerformanceGateway: RemoteGateway {
    private var current: JSONValue
    private var prepared: JSONValue?
    private var pending: CheckedContinuation<RemoteEvent, any Error>?
    private(set) var requests: [[String: String]] = []
    var isWaiting: Bool { pending != nil }
    init(initialPage: JSONValue) { current = initialPage }
    func useImmediate(_ page: JSONValue) { current = page }
    func arm(_ page: JSONValue) throws {
        guard prepared == nil, pending == nil else { throw TransportError.invalidResponse }
        prepared = page
    }
    func release() {
        guard let prepared, let pending else { return }
        current = prepared; self.prepared = nil; self.pending = nil
        pending.resume(returning: RemoteEvent(eventType: "coding.messages.list.result", payload: prepared))
    }
    func cancelPending() { pending?.resume(throwing: TransportError.cancelled); pending = nil; prepared = nil }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        if command.type == "host.capabilities.get" {
            return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([.string("conversation.messages.pagination.v1")])]))
        }
        guard command.type == "coding.messages.list" else { throw TransportError.remote("unsupported_command") }
        requests.append(["type": command.type, "before": command.payload["beforeCursor"].stringValue ?? "nil",
                         "after": command.payload["afterCursor"].stringValue ?? "nil",
                         "anchor": command.payload["anchorMessageId"].stringValue ?? "nil",
                         "response": prepared == nil ? "immediate" : "controlled"])
        if requests.count > 256 { requests.removeFirst(requests.count - 256) }
        try Task.checkCancellation()
        if prepared != nil { return try await withCheckedThrowingContinuation { pending = $0 } }
        return RemoteEvent(eventType: "coding.messages.list.result", payload: current)
    }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
}
