#if DEBUG
import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class NativeLayoutTests: XCTestCase {
    // TODO(main agent): the v1 pairing, device list/detail and 我的 pages were covered here. Add the v2 pages
    // (sign-in, 我的电脑, target chooser, work menu, inbox, 我的) to `testCoreFormsAtLargestTypeAcrossWidthsAndThemes`
    // with their `contentReady` conditions once their rewrites land; this file only checks pages whose layout is stable.
    func testCoreFormsAtLargestTypeAcrossWidthsAndThemes() async throws {
        let fixture = try await makeEnvironment()
        defer { fixture.environment.disconnect(); fixture.defaults.removePersistentDomain(forName: fixture.suite); try? FileManager.default.removeItem(at: fixture.directory) }
        let context = try fixture.environment.makeContext()
        for width in [320.0, 375.0, 768.0, 1024.0] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let pages: [(String, UIViewController)] = [
                    ("host-settings", HostSettingsViewController(context: context)),
                    ("account", AccountViewController(context: context)),
                    ("providers", ModelProvidersViewController(context: context, store: ModelProvidersStore()))
                ]
                for (name, controller) in pages {
                    try await check(controller, name: name, width: width, style: style)
                }
            }
        }
    }

    func testConversationAndReaderAtLargestTypeAcrossWidthsAndThemes() async throws {
        let fixture = try await makeEnvironment()
        defer { fixture.environment.disconnect(); fixture.defaults.removePersistentDomain(forName: fixture.suite); try? FileManager.default.removeItem(at: fixture.directory) }
        let context = try fixture.environment.makeContext()
        let repository = ConversationRepository(gateway: context.gateway, mode: .coding)
        let conversation = try Conversation(.object(["id": .string("session"), "workspaceId": .string("workspace"), "title": .string("较长的中文会话标题与原生阅读验证")]))
        let message = try ConversationMessage(.object(["id": .string("layout-message"), "role": .string("assistant"),
            "content": .string(String(repeating: "中文正文与 `Swift code`，辅助字号应当换行，阅读按钮仍可访问。\n\n", count: 130))]))
        for width in [320.0, 375.0, 768.0, 1024.0] {
            for style in [UIUserInterfaceStyle.light, .dark] {
                let state = ConversationState(repository: repository, conversation: conversation, mode: .coding, binding: context.binding.id,
                    drafts: fixture.environment.drafts, preferences: fixture.environment.preferences, isCurrent: { true })
                try await check(ConversationViewController(state: state), name: "conversation", width: width, style: style)
                let reader = MessageContentReader(repository: repository, session: "session", message: message)
                try await check(MessageReaderViewController(reader: reader, title: "原生长消息阅读"), name: "reader", width: width, style: style)
                let gateway = context.gateway
                try await check(SessionInsightsViewController(session: conversation, goals: true) { SessionInsightsRepository(gateway: gateway, mode: .coding) },
                                name: "insights", width: width, style: style)
            }
        }
    }

    private func check(_ controller: UIViewController, name: String, width: Double, style: UIUserInterfaceStyle) async throws {
        let navigation = UINavigationController(rootViewController: controller)
        navigation.overrideUserInterfaceStyle = style
        navigation.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 900))
        window.rootViewController = navigation
        window.isHidden = false
        defer { window.isHidden = true; window.rootViewController = nil }
        navigation.view.frame = window.bounds
        navigation.view.setNeedsLayout(); navigation.view.layoutIfNeeded()
        var ready = false
        for _ in 0..<400 {
            navigation.view.layoutIfNeeded(); controller.view.layoutIfNeeded()
            if contentReady(controller, name: name) { ready = true; break }
            try await Task.sleep(for: .milliseconds(5))
        }
        XCTAssertTrue(ready, "\(name) must finish loading successful fixture content before layout can be measured")
        guard ready else { return }
        XCTAssertEqual(controller.view.bounds.width, width, accuracy: 1, "\(name) must use the requested container width")
        XCTAssertEqual(controller.traitCollection.preferredContentSizeCategory, .accessibilityExtraExtraExtraLarge)
        XCTAssertEqual(controller.traitCollection.userInterfaceStyle, style)
        var inspected = 0
        for view in descendants(controller.view) where isVisible(view, in: controller.view) {
            let isControl = view is UIButton || view is UITextView || view is UILabel || view is UITableView || view is UICollectionView
            guard isControl else { continue }
            inspected += 1
            let frame = view.convert(view.bounds, to: controller.view)
            XCTAssertTrue(frame.origin.x.isFinite && frame.origin.y.isFinite && frame.width.isFinite && frame.height.isFinite, "\(name): finite layout")
            XCTAssertGreaterThanOrEqual(frame.width, 0)
            XCTAssertGreaterThanOrEqual(frame.height, 0)
            XCTAssertGreaterThanOrEqual(frame.minX, -1, "\(name), \(width)pt, \(type(of: view)): clipped leading edge")
            XCTAssertLessThanOrEqual(frame.maxX, controller.view.bounds.width + 1, "\(name), \(width)pt, \(type(of: view)): clipped trailing edge")
            if view is UIButton || view is UITextView {
                XCTAssertFalse(view.hasAmbiguousLayout, "\(name), \(width)pt, \(type(of: view)), id=\(view.accessibilityIdentifier ?? "none"): ambiguous control")
            }
            if let label = view as? UILabel, label.adjustsFontForContentSizeCategory, label.numberOfLines == 0,
               label.text?.isEmpty == false, label.bounds.width > 0 {
                let needed = label.sizeThatFits(CGSize(width: label.bounds.width, height: CGFloat.greatestFiniteMagnitude)).height
                XCTAssertLessThanOrEqual(needed, label.bounds.height + 2, "\(name): multiline Dynamic Type label is vertically clipped")
            }
            if let text = view as? UITextView, text.accessibilityIdentifier == "message.fullContent" {
                XCTAssertFalse(text.text.isEmpty)
                XCTAssertLessThanOrEqual(text.text.utf8.count, 8192)
                XCTAssertGreaterThan(text.bounds.height, 0, "Reader must keep a usable scrollable text viewport")
            }
        }
        XCTAssertGreaterThan(inspected, 0, "\(name) must render real native content")
        let attachment = XCTAttachment(string: "page=\(name) width=\(width) height=900 category=AXXXL theme=\(style == .dark ? "dark" : "light") inspectedNativeViews=\(inspected)\nContainer layout only; this does not simulate another device, keyboard geometry, VoiceOver gestures or iPad multitasking.")
        attachment.name = "layout-\(name)-\(Int(width))-\(style.rawValue)"; attachment.lifetime = .keepAlways; add(attachment)
    }

    private func descendants(_ view: UIView) -> [UIView] { [view] + view.subviews.flatMap(descendants) }
    private func contentReady(_ controller: UIViewController, name: String) -> Bool {
        if let conversation = controller as? ConversationViewController {
            return conversation.state.window.visibleMessages.count >= 3 && !conversation.state.loading && conversation.state.errorText == nil
        }
        if name == "reader" {
            return descendants(controller.view).compactMap { $0 as? UITextView }
                .contains { $0.accessibilityIdentifier == "message.fullContent" && !$0.text.isEmpty }
        }
        if name == "insights" {
            // The goal page has read the fixture host: its lines and the editable fields are shown.
            let views = descendants(controller.view)
            return views.contains { ($0 as? UILabel)?.text == "尚未设置目标" }
                && views.contains { $0.accessibilityIdentifier == "insights.objective" && !$0.isHidden && ($0 as? UITextView)?.isEditable == true }
        }
        guard let table = (controller as? UITableViewController)?.tableView else { return false }
        let identifiers = (table.dataSource as? UITableViewDiffableDataSource<Int, String>)?.snapshot().itemIdentifiers ?? []
        switch name {
        case "host-settings": return identifiers.contains("defaults") && identifiers.contains("runtime")
        case "account": return identifiers.contains("detail.0")
        case "providers": return identifiers.contains("provider.p1")
        default: return false
        }
    }
    private func isVisible(_ view: UIView, in root: UIView) -> Bool {
        var current: UIView? = view
        while let currentView = current {
            if currentView.isHidden || currentView.alpha < 0.01 { return false }
            if currentView === root { break }
            current = currentView.superview
        }
        let frame = view.convert(view.bounds, to: root)
        return !frame.isEmpty && frame.intersects(root.bounds)
    }
    private func makeEnvironment() async throws -> (environment: AppEnvironment, defaults: UserDefaults, suite: String, directory: URL) {
        let suite = "com.mycodex.mobile.layout-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MyCodex-LayoutTest-" + UUID().uuidString)
        let environment = try await UIHarness.environment(defaults: defaults, diagnosticsDirectory: directory)
        await environment.start()
        for _ in 0..<200 {
            if environment.isReady { return (environment, defaults, suite, directory) }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TransportError.timeout
    }
}
#endif
