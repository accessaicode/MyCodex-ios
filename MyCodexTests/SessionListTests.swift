import UIKit
import XCTest
@testable import MyCodex

/// The session list's date headings, title search and "待处理" mark.
@MainActor
final class SessionListTests: XCTestCase {
    // MARK: Rules

    /// Groups follow the phone's calendar days, not 24-hour spans, and keep the host's order.
    func testSessionsAreGroupedByLocalCalendarDayInHostOrder() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Shanghai"))
        let now = try date("2026-11-23T01:00:00Z")   // 09:00 on the 23rd in Shanghai
        let sessions = try [
            session("week-start", updated: "2026-11-17T00:00:00Z"),       // Six days ago.
            session("today-late", updated: "2026-11-22T16:00:00Z"),       // Midnight in Shanghai.
            session("yesterday", updated: "2026-11-22T15:59:59Z"),
            session("no-time"),
            session("future", updated: "2026-11-24T10:00:00Z"),
            session("before-yesterday", updated: "2026-11-21T15:59:59Z"),
            session("old", updated: "2026-11-16T15:59:59Z"),              // Seven days ago.
            session("created", created: "2026-11-23T00:30:00.000Z"),
            session("unreadable", updated: "昨天"),
        ]
        let groups = SessionListSections.make(sessions, query: "", now: now, calendar: calendar)
        XCTAssertEqual(groups.map(\.group.title), ["今天", "昨天", "最近 7 天", "更早"])
        XCTAssertEqual(groups.map { $0.sessions.map(\.id) }, [["today-late", "future", "created"], ["yesterday"],
                                                             ["week-start", "before-yesterday"], ["no-time", "old", "unreadable"]])
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "UTC"))
        XCTAssertEqual(SessionListSections.make([sessions[1]], query: "", now: now, calendar: calendar).map(\.group), [.yesterday],
                       "The same moment is another day elsewhere")
        XCTAssertEqual(SessionListSections.make([sessions[6]], query: "", now: now, calendar: calendar).map(\.group), [.earlier], "Empty groups are left out")
        XCTAssertEqual(SessionListSections.make([], query: "", now: now, calendar: calendar), [])
    }

    func testSearchMatchesTitlesIgnoringCaseAndSurroundingBlanks() throws {
        let sessions = try [session("a", title: "Fix Login 页面"), session("b", title: "整理文档"), session("login", title: "其他")]
        func found(_ query: String) -> [String] { SessionListSections.make(sessions, query: query).flatMap(\.sessions).map(\.id) }
        XCTAssertEqual(found("  login\n"), ["a"], "Only the title is searched, not the ID")
        XCTAssertEqual(found("文档"), ["b"])
        XCTAssertEqual(found("  "), ["a", "b", "login"], "A blank search shows everything")
        XCTAssertEqual(found("Login 文档"), [])
    }

    // MARK: Page

    /// Pinyin that is still being composed is not a search: the list would go empty at every letter.
    func testTextStillBeingComposedDoesNotFilter() async throws {
        let page = try await makePage([session("a", title: "登录页面"), session("b", title: "整理文档")])
        defer { page.close() }
        page.controller.view.window?.makeKey()
        XCTAssertTrue(page.search.becomeFirstResponder())
        page.compose("deng lu")
        XCTAssertEqual(page.titles, ["登录页面", "整理文档"]); XCTAssertNil(page.emptyText)
        page.type("登录")
        XCTAssertEqual(page.titles, ["登录页面"])
        // The next word is composed after the first: the list keeps the search it had.
        page.compose("ye")
        await page.reload()
        XCTAssertEqual(page.titles, ["登录页面"]); XCTAssertNil(page.emptyText)
        // Leaving the field keeps the letters in it, so the list is searched for them.
        page.search.resignFirstResponder()
        XCTAssertEqual(page.search.text, "登录ye")
        XCTAssertEqual(page.titles, []); XCTAssertEqual(page.emptyText, "没有匹配的会话")
    }

    func testListShowsDateHeadingsAndFiltersWithoutAskingTheComputer() async throws {
        let page = try await makePage([session("a", title: "登录页面", updated: ago(minutes: 5)), session("b", title: "整理文档", updated: ago(minutes: 60 * 24 * 30)),
                                       session("c", title: "登录接口", updated: ago(minutes: 60 * 24 * 40))])
        defer { page.close() }
        XCTAssertEqual(page.headings, ["今天", "更早"]); XCTAssertEqual(page.titles, ["登录页面", "整理文档", "登录接口"])
        XCTAssertFalse(page.search.isHidden)
        XCTAssertGreaterThanOrEqual(page.search.frame.height, 44)
        let requests = await page.gateway.lists

        page.type("登录")
        XCTAssertEqual(page.titles, ["登录页面", "登录接口"])
        page.type("接口")
        XCTAssertEqual(page.headings, ["更早"], "A heading without matches goes too"); XCTAssertEqual(page.titles, ["登录接口"])
        XCTAssertNil(page.emptyText)
        page.type("没有这个")
        XCTAssertEqual(page.titles, []); XCTAssertEqual(page.emptyText, "没有匹配的会话")
        XCTAssertFalse(page.search.isHidden, "The search can still be changed")
        page.type("")
        XCTAssertEqual(page.titles.count, 3); XCTAssertNil(page.emptyText)
        let after = await page.gateway.lists
        XCTAssertEqual(after, requests)
    }

    func testSearchIsHiddenWithoutSessionsAndAfterAFailedLoad() async throws {
        let empty = try await makePage([])
        defer { empty.close() }
        XCTAssertTrue(empty.search.isHidden); XCTAssertEqual(empty.emptyText, "还没有会话。可从右上角新建会话。")
        let failed = try await makePage(nil)
        defer { failed.close() }
        XCTAssertTrue(failed.search.isHidden); XCTAssertNil(failed.emptyText)
    }

    /// After a write VoiceOver goes to a row that is on the page: among the rows the search shows,
    /// or to the search field when it hides the session, or to the empty message without any row.
    func testFocusAfterAWriteStaysOnThePageWhileSearching() async throws {
        let page = try await makePage([session("a", title: "登录页面", updated: ago(minutes: 1)), session("b", title: "整理文档", updated: ago(minutes: 2)),
                                       session("c", title: "登录接口", updated: ago(minutes: 3))])
        defer { page.close() }
        let focus = FocusRecorder(); defer { focus.stop() }
        page.type("登录")
        try page.perform("归档", on: "登录页面")
        await waitUntil { !focus.layoutTargets.isEmpty }
        XCTAssertEqual(page.titles, ["登录接口"])
        XCTAssertEqual((focus.layoutTargets.last as? UITableViewCell).flatMap(page.title), "登录接口", "The neighbour the search shows, not 整理文档")

        await page.gateway.failWrites()
        try page.perform("归档", on: "登录接口")
        page.type("流程")
        await waitUntil { focus.layoutTargets.count >= 2 }
        XCTAssertTrue(focus.layoutTargets.last === page.emptyLabel, "No row is left to focus")
    }

    func testFocusMovesToTheSearchFieldWhenItHidesTheSession() async throws {
        let page = try await makePage([session("a", title: "登录页面"), session("b", title: "整理文档")])
        defer { page.close() }
        let focus = FocusRecorder(); defer { focus.stop() }
        await page.gateway.holdWrites()
        try page.perform("归档", on: "登录页面")
        page.type("文档")
        await page.gateway.failWrites()
        await waitUntil { !focus.layoutTargets.isEmpty }
        XCTAssertTrue(focus.layoutTargets.last === page.search)
        XCTAssertEqual(page.titles, ["整理文档"])
    }

    /// "待处理" follows the title for exactly the sessions with a request the phone can answer.
    func testPendingRequestsMarkTheirSession() async throws {
        let gateway = SessionListGateway([try session("a", title: "登录页面", updated: ago(minutes: 5)), try session("b", title: "整理文档")])
        await gateway.setPending([Self.request("approval.requested", "r1", session: "a"), Self.request("future.requested", "r2", session: "b")])
        let store = InteractionStore(gateway: gateway, hostName: "合成电脑", isCurrent: { true })
        await store.start()
        defer { store.invalidate() }
        let page = try await makePage(gateway: gateway, store: store)
        defer { page.close() }
        XCTAssertEqual(page.details, ["待处理，5分钟前", nil], "An unsupported request cannot be answered here")

        // Read again after a turn: the mark stays until the answer is known.
        await gateway.holdPending()
        store.recheckAfterTurn()
        await waitUntil { store.loading }
        XCTAssertFalse(store.ready); XCTAssertEqual(page.details.first, "待处理，5分钟前")
        await gateway.setPending([Self.request("tool.input.requested", "r3", session: "b")])
        await waitUntil { store.ready }
        XCTAssertEqual(page.details, ["5分钟前", "待处理"])

        page.controller.isCurrent = { false }
        XCTAssertEqual(page.details, ["5分钟前", nil], "Unknown while the target is not connected")
    }

    // MARK: Support

    private func date(_ text: String) throws -> Date { try XCTUnwrap(ISO8601DateFormatter().date(from: text)) }
    private func ago(minutes: Double) -> String { ISO8601DateFormatter().string(from: Date(timeIntervalSinceNow: -minutes * 60 - 5)) }
    private func session(_ id: String, title: String? = nil, updated: String? = nil, created: String? = nil) throws -> Conversation {
        try Conversation(.object(["id": .string(id), "title": .string(title ?? id), "updatedAt": updated.map(JSONValue.string) ?? .null,
                                  "createdAt": created.map(JSONValue.string) ?? .null]))
    }
    private static func request(_ type: String, _ id: String, session: String) -> JSONValue {
        .object(["eventType": .string(type), "payload": .object(["requestId": .string(id), "sessionId": .string(session), "title": .string("合成请求"),
            "questions": .array([.object(["id": .string("q"), "question": .string("问题")])])])])
    }
    private func makePage(_ sessions: [Conversation]?) async throws -> SessionListPage {
        try await makePage(gateway: SessionListGateway(sessions), store: nil)
    }
    private func makePage(gateway: SessionListGateway, store: InteractionStore?) async throws -> SessionListPage {
        let context = RemoteContext(binding: TestBindings.make(), gateway: gateway, generation: 1, interactionStore: store)
        let controller = SessionsViewController(workspace: try Workspace(.object(["id": .string("w"), "name": .string("合成项目")])), mode: .coding,
                                                repository: ConversationRepository(gateway: gateway, mode: .coding), context: context,
                                                drafts: DraftStore(files: MemoryDraftFiles()))
        let page = try SessionListPage(controller: controller, gateway: gateway)
        await waitUntil { await gateway.lists > 0 && page.settled }
        return page
    }
}

@MainActor
private final class SessionListPage {
    let controller: SessionsViewController
    let gateway: SessionListGateway
    let search: UISearchTextField
    private let window: UIWindow
    private var table: UITableView { controller.tableView }

    init(controller: SessionsViewController, gateway: SessionListGateway) throws {
        self.controller = controller; self.gateway = gateway
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 812))
        window.rootViewController = UINavigationController(rootViewController: controller); window.isHidden = false
        window.layoutIfNeeded()
        search = try XCTUnwrap(Self.descendants(controller.view).compactMap { $0 as? UISearchTextField }.first)
    }
    /// The first load is shown, as rows or as a message.
    var settled: Bool { !titles.isEmpty || emptyText != nil || Self.descendants(controller.view).contains { ($0 as? UILabel)?.text?.hasPrefix("会话加载失败") == true } }
    private var cells: [UITableViewCell] {
        (0..<table.numberOfSections).flatMap { section in
            (0..<table.numberOfRows(inSection: section)).compactMap { table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: $0, section: section)) }
        }
    }
    private func content(_ cell: UITableViewCell) -> UIListContentConfiguration? { cell.contentConfiguration as? UIListContentConfiguration }
    func title(_ cell: UITableViewCell) -> String? { content(cell)?.text }
    var titles: [String] { cells.compactMap(title) }
    var details: [String?] { cells.map { content($0)?.secondaryAttributedText?.string ?? content($0)?.secondaryText } }
    var headings: [String?] { (0..<table.numberOfSections).map { table.dataSource?.tableView?(table, titleForHeaderInSection: $0) } }
    var emptyLabel: UILabel? { Self.descendants(controller.view).compactMap { $0 as? UILabel }.first { $0.accessibilityIdentifier == "list.empty.text" } }
    var emptyText: String? { emptyLabel?.text }
    func type(_ text: String) {
        search.text = text; search.sendActions(for: .editingChanged)
        window.layoutIfNeeded()
    }
    /// Text an input method shows in the field before a candidate is chosen.
    func compose(_ text: String) {
        search.setMarkedText(text, selectedRange: NSRange(location: text.utf16.count, length: 0)); search.sendActions(for: .editingChanged)
        window.layoutIfNeeded()
    }
    func reload() async {
        let before = await gateway.lists
        controller.refreshControl?.sendActions(for: .valueChanged)
        for _ in 0..<400 { if await gateway.lists > before { break }; try? await Task.sleep(for: .milliseconds(5)) }
        try? await Task.sleep(for: .milliseconds(50))
    }
    /// Runs a row's VoiceOver action.
    func perform(_ name: String, on title: String) throws {
        let cell = try XCTUnwrap(cells.first { self.title($0) == title })
        let action = try XCTUnwrap(cell.accessibilityCustomActions?.first { $0.name == name })
        _ = action.actionHandler?(action)
    }
    func close() { window.isHidden = true; window.rootViewController = nil }
    private static func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
}

private actor SessionListGateway: RemoteGateway {
    private var sessions: [Conversation]?
    private var pending: [JSONValue] = []
    private var pendingHeld = false, writesHeld = false, writesFail = false
    private(set) var lists = 0
    init(_ sessions: [Conversation]?) { self.sessions = sessions }
    func setPending(_ events: [JSONValue]) { pending = events; pendingHeld = false }
    func holdPending() { pendingHeld = true }
    func holdWrites() { writesHeld = true }
    func failWrites() { writesFail = true; writesHeld = false }
    nonisolated func events() -> AsyncStream<RemoteEvent> { AsyncStream { _ in } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        switch command.type {
        case "coding.sessions.list":
            lists += 1
            guard let sessions else { throw TransportError.timeout }
            let rows: [JSONValue] = sessions.map { .object(["id": .string($0.id), "title": .string($0.title),
                "updatedAt": $0.updatedAt.map(JSONValue.string) ?? .null, "createdAt": $0.createdAt.map(JSONValue.string) ?? .null]) }
            return RemoteEvent(eventType: "coding.sessions.list.result", payload: .object(["sessions": .array(rows)]))
        case "interaction.pending.list":
            while pendingHeld { try await Task.sleep(for: .milliseconds(5)) }
            return RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array(pending)]))
        case "coding.session.archive":
            while writesHeld { try await Task.sleep(for: .milliseconds(5)) }
            if writesFail { throw TransportError.remote("host_busy") }
            sessions?.removeAll { $0.id == command.payload["sessionId"].stringValue }
            return RemoteEvent(eventType: "coding.session.operation.result", payload: .object(["removed": .bool(true)]))
        default: throw TransportError.remote("unsupported_command")
        }
    }
}
