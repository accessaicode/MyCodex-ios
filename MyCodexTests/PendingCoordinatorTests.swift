import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class PendingCoordinatorTests: XCTestCase {
    func testOneSharedStoreKeepsOneSubscriptionWhenPagesRefresh() async throws {
        let gateway = PendingGateway(snapshot: [Self.request("a")])
        let coordinator = PendingInteractionCoordinator()
        _ = try await coordinator.activate(binding: Self.binding(), gateway: gateway, isCurrent: { true })
        let store = try XCTUnwrap(coordinator.store)
        XCTAssertEqual(coordinator.count, 1)
        let first = Task { await store.start() }, second = Task { await store.start() }
        await first.value; await second.value
        let subscriptions = await gateway.subscriptions
        XCTAssertEqual(subscriptions, 1)
        XCTAssertEqual(coordinator.count, 1)
        coordinator.invalidate()
        XCTAssertNil(coordinator.count)
        XCTAssertNil(coordinator.store)
        XCTAssertFalse(store.current)
    }

    func testCompletionBeforeInitialSnapshotCannotCreateGlobalBadge() async throws {
        let gateway = PendingGateway(snapshot: [Self.request("a")], hold: true)
        let coordinator = PendingInteractionCoordinator()
        let activation = Task { try await coordinator.activate(binding: Self.binding(), gateway: gateway, isCurrent: { true }) }
        await eventually { await gateway.waiting }
        await gateway.emit(RemoteEvent(eventType: "approval.completed", payload: .object(["requestId": .string("a")])))
        await gateway.release()
        _ = try await activation.value
        await eventually { coordinator.count == 0 }
        XCTAssertEqual(coordinator.count, 0)
        coordinator.invalidate()
    }

    func testClosedEventStreamRejectsLateInitialSnapshot() async throws {
        let gateway = PendingGateway(snapshot: [Self.request("stale")], hold: true)
        let coordinator = PendingInteractionCoordinator()
        let activation = Task { try await coordinator.activate(binding: Self.binding(), gateway: gateway, isCurrent: { true }) }
        await eventually { await gateway.waiting }
        await gateway.finishEvents()
        await eventually { coordinator.store?.synchronizationFailure != nil }
        await gateway.release()
        do { _ = try await activation.value; XCTFail("A snapshot cannot restore a closed event stream") }
        catch { XCTAssertEqual(error as? TransportError, .disconnected) }
        XCTAssertNil(coordinator.count)
        XCTAssertFalse(coordinator.store?.ready ?? true)
        XCTAssertTrue(coordinator.store?.requests.isEmpty == true)
        coordinator.invalidate()
    }

    func testLegacyFallbackRefusesAnIncompleteLiveBaseline() async throws {
        let goodGateway = PendingGateway(snapshotError: .remote("unsupported_command"))
        let good = PendingInteractionCoordinator()
        let payload = try await good.activate(binding: Self.binding(), gateway: goodGateway, isCurrent: { true })
        XCTAssertEqual(payload, .null)
        XCTAssertTrue(good.store?.liveOnly == true); XCTAssertTrue(good.store?.ready == true)
        good.invalidate()

        let badGateway = PendingGateway(hold: true, snapshotError: .remote("unsupported_command"))
        let bad = PendingInteractionCoordinator()
        let activation = Task { try await bad.activate(binding: Self.binding(), gateway: badGateway, isCurrent: { true }) }
        await eventually { await badGateway.waiting }
        // Like Android RemotePayloadModels, a request without any request id is dropped on its own
        // instead of failing the whole index. A host without snapshots then has an incomplete live
        // baseline, so the live-only fallback is still refused.
        await badGateway.emit(RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string("")])))
        for _ in 0..<20 { await Task.yield() }
        await badGateway.release()
        do { _ = try await activation.value; XCTFail("Unsupported snapshot must not hide a skipped live request") } catch {}
        XCTAssertFalse(bad.store?.ready ?? true); XCTAssertNil(bad.count)
        XCTAssertTrue(bad.store?.requests.isEmpty == true, "The malformed entry is never shown")
        bad.invalidate()
    }

    func testNewRequestAnnouncesOnceAndInvalidationCancelsLateAnnouncement() async throws {
        let gateway = PendingGateway()
        let recorder = AnnouncementRecorder()
        let coordinator = PendingInteractionCoordinator(announce: { recorder.values.append($0) })
        _ = try await coordinator.activate(binding: Self.binding(), gateway: gateway, isCurrent: { true })
        let requested = Self.event("new")
        await gateway.emit(requested); await gateway.emit(requested)
        await eventually { coordinator.count == 1 }
        await eventually { recorder.values.count == 1 }
        await gateway.emit(requested)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(recorder.values.count, 1)
        await gateway.emit(Self.event("late"))
        await eventually { coordinator.count == 2 }
        coordinator.invalidate()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(coordinator.count)
        XCTAssertEqual(recorder.values.count, 1)
    }

    func testOldGenerationLateSnapshotCannotReplaceNewCount() async throws {
        let old = PendingGateway(snapshot: [Self.request("old")], hold: true)
        let current = PendingGateway(snapshot: [])
        let coordinator = PendingInteractionCoordinator()
        let activation = Task { try await coordinator.activate(binding: Self.binding(), gateway: old, isCurrent: { true }) }
        await eventually { await old.waiting }
        _ = try await coordinator.activate(binding: Self.binding(), gateway: current, isCurrent: { true })
        await old.release()
        do { _ = try await activation.value; XCTFail("Obsolete activation must fail") } catch {}
        await old.emit(Self.event("late"))
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(coordinator.count, 0)
        coordinator.invalidate()
    }

    func testEnvironmentSharesInitialSnapshotAndClearsCountInBackground() async throws {
        let gateway = PendingGateway(snapshot: [Self.request("pending")])
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [gateway])
        defer { harness.cleanup() }
        let environment = harness.environment()
        await environment.start()
        await eventually { environment.isReady && environment.pendingInteractions.count == 1 }
        let types = await gateway.types
        XCTAssertEqual(types, ["host.capabilities.get", "interaction.pending.list"])
        let context = try environment.makeContext()
        XCTAssertTrue(context.interactionStore === environment.pendingInteractions.store)
        XCTAssertEqual(environment.pendingSnapshot["events"].arrayValue?.count, 1)
        // TODO(main agent): the v1 test also checked the 我的 tab badge and the "settings.pending" row. The v2 shell
        // (MainTabBarController / MySettingsViewController) is being rewritten; re-add a UI assertion for the
        // pending-interaction entry point once its final location is settled.
        environment.enterBackground()
        XCTAssertNil(environment.pendingInteractions.count)
        XCTAssertNil(environment.pendingInteractions.store)
        XCTAssertEqual(environment.pendingSnapshot, .null)
        XCTAssertThrowsError(try environment.makeContext())
    }

    func testAboutLoadsBundledPrivacyAndLicenseIntoSelectableNativeText() async throws {
        // 我的 → 关于与帮助 → 隐私与许可 → each bundled notice.
        let harness = try await EnvironmentHarness.make(signedIn: false)
        defer { harness.cleanup() }
        let environment = harness.environment()
        let settings = MySettingsViewController(environment: environment)
        let navigation = UINavigationController(rootViewController: settings)
        settings.loadViewIfNeeded()
        let aboutIndex = try indexPath(settings, id: "settings.about")
        settings.tableView(settings.tableView, didSelectRowAt: aboutIndex)
        let about = try XCTUnwrap(navigation.topViewController as? SettingsListController)
        about.loadViewIfNeeded()
        // Android `AboutPage`: "MyCodex <version>" (the only place the version is shown), then 检查更新 and 分享诊断日志.
        // iOS adds one row for the privacy and licence material.
        let version = try XCTUnwrap(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
        XCTAssertEqual(about.tableView.dataSource?.tableView?(about.tableView, titleForHeaderInSection: 0), "MyCodex " + version)
        XCTAssertEqual(rowIDs(about), ["settings.update", "settings.diagnostics", "settings.privacyLicenses"])
        let update = try cell(about, id: "settings.update")
        XCTAssertEqual((update.contentConfiguration as? UIListContentConfiguration)?.text, "检查更新")
        XCTAssertNil((update.contentConfiguration as? UIListContentConfiguration)?.secondaryText, "The heading already names the version")
        XCTAssertTrue(update.accessibilityTraits.contains(.button), "检查更新 opens TestFlight or says to use the App Store")
        about.tableView(about.tableView, didSelectRowAt: try indexPath(about, id: "settings.privacyLicenses"))
        let privacy = try XCTUnwrap(navigation.topViewController as? SettingsListController)
        XCTAssertEqual(privacy.title, "隐私与许可")
        privacy.loadViewIfNeeded()
        XCTAssertEqual(rowIDs(privacy), ["settings.privacy", "settings.permissions", "settings.privacyNotice", "settings.thirdParty", "settings.libraries"])
        for (id, resource) in [("settings.privacyNotice", "PrivacyNotice"), ("settings.thirdParty", "ThirdPartyNotices")] {
            privacy.tableView(privacy.tableView, didSelectRowAt: try indexPath(privacy, id: id))
            let notice = try XCTUnwrap(navigation.topViewController)
            notice.loadViewIfNeeded()
            let text = try XCTUnwrap(find(notice.view, id: "notice.content") as? UITextView)
            let copy = try XCTUnwrap(find(notice.view, id: "notice.copy") as? UIButton)
            await eventually { copy.isEnabled }
            let url = try XCTUnwrap(Bundle.main.url(forResource: resource, withExtension: "txt") ?? Bundle.main.url(forResource: resource, withExtension: "txt", subdirectory: "Resources"))
            XCTAssertEqual(text.text, try String(contentsOf: url, encoding: .utf8))
            XCTAssertTrue(text.isSelectable); XCTAssertFalse(text.isEditable)
            XCTAssertEqual(text.dataDetectorTypes, [])
            navigation.popViewController(animated: false)
        }
    }

    /// Only a TestFlight install (sandbox receipt) is sent to TestFlight; there is no App Store ID yet.
    func testUpdateChannelOpensTestFlightOnlyForTestFlightInstalls() {
        XCTAssertEqual(UpdateChannel.detect(receiptURL: URL(fileURLWithPath: "/app/StoreKit/sandboxReceipt")), .testFlight)
        XCTAssertEqual(UpdateChannel.detect(receiptURL: URL(fileURLWithPath: "/app/StoreKit/receipt")), .appStore)
        XCTAssertEqual(UpdateChannel.detect(receiptURL: nil), .appStore)
    }

    /// Android `LocalSettingsPage`: "主题", "通知" (系统通知) and "音效提示" groups under their headings.
    func testLocalSettingsGroupThemesNotificationsAndSoundsUnderHeadings() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: false)
        defer { harness.cleanup() }
        let settings = MySettingsViewController(environment: harness.environment())
        let navigation = UINavigationController(rootViewController: settings)
        settings.loadViewIfNeeded()
        settings.tableView(settings.tableView, didSelectRowAt: try indexPath(settings, id: "settings.local"))
        let local = try XCTUnwrap(navigation.topViewController as? SettingsListController)
        local.loadViewIfNeeded()
        XCTAssertEqual(local.title, "设置")
        let table = try XCTUnwrap(local.tableView), source = try XCTUnwrap(table.dataSource)
        XCTAssertEqual(table.numberOfSections, 3)
        XCTAssertEqual(source.tableView?(table, titleForHeaderInSection: 0), "主题")
        XCTAssertEqual(source.tableView?(table, titleForHeaderInSection: 1), "通知")
        XCTAssertEqual(source.tableView?(table, titleForFooterInSection: 1), "任务完成或需要审批时提醒你，点按打开对应会话。锁屏是否显示内容，由系统的“显示预览”决定。")
        XCTAssertEqual(source.tableView?(table, titleForHeaderInSection: 2), "音效提示")
        XCTAssertEqual(source.tableView?(table, titleForFooterInSection: 2), "离开应用后，任务仍由电脑继续执行；返回时同步结果。")
        XCTAssertEqual(rowIDs(local), ["settings.theme.system", "settings.theme.light", "settings.theme.dark",
                                       "settings.notifications.system",
                                       "settings.sound.turnCompleted", "settings.sound.subAgentCompleted",
                                       "settings.sound.approvalRequested", "settings.sound.messageSent"])
    }

    private func rowIDs(_ controller: SettingsListController) -> [String] {
        let table = controller.tableView!
        return (0..<table.numberOfSections).flatMap { section in
            (0..<table.numberOfRows(inSection: section)).compactMap {
                table.dataSource?.tableView(table, cellForRowAt: IndexPath(row: $0, section: section)).accessibilityIdentifier
            }
        }
    }
    private func indexPath(_ controller: SettingsListController, id: String) throws -> IndexPath {
        let table = controller.tableView!
        for section in 0..<table.numberOfSections {
            for row in 0..<table.numberOfRows(inSection: section) {
                let index = IndexPath(row: row, section: section)
                if table.dataSource?.tableView(table, cellForRowAt: index).accessibilityIdentifier == id { return index }
            }
        }
        XCTFail("Missing fixed entry \(id)"); throw TransportError.invalidResponse
    }
    private func cell(_ controller: SettingsListController, id: String) throws -> UITableViewCell {
        let index = try indexPath(controller, id: id)
        return try XCTUnwrap(controller.tableView.dataSource?.tableView(controller.tableView, cellForRowAt: index))
    }
    private func find(_ view: UIView, id: String) -> UIView? {
        if view.accessibilityIdentifier == id { return view }
        return view.subviews.lazy.compactMap { self.find($0, id: id) }.first
    }
    private func eventually(_ predicate: () async -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 {
            if await predicate() { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("Pending coordinator did not reach expected state", file: file, line: line)
    }
    private static func request(_ id: String) -> JSONValue { .object(["eventType": .string("approval.requested"), "payload": .object(["requestId": .string(id), "questionText": .string("合成问题")])]) }
    private static func event(_ id: String) -> RemoteEvent { RemoteEvent(eventType: "approval.requested", payload: .object(["requestId": .string(id), "questionText": .string("合成问题")])) }
    private static func binding() -> TrustedBinding { TestBindings.make(hostName: "合成电脑") }
}

@MainActor private final class AnnouncementRecorder { var values: [String] = [] }
private actor PendingGateway: ClientConnection {
    private let snapshot: [JSONValue]
    private var hold: Bool
    private let snapshotError: TransportError?
    private var pending: CheckedContinuation<RemoteEvent, any Error>?
    private var continuations: [AsyncStream<RemoteEvent>.Continuation] = []
    private(set) var subscriptions = 0
    private(set) var types: [String] = []
    var waiting: Bool { pending != nil }
    init(snapshot: [JSONValue] = [], hold: Bool = false, snapshotError: TransportError? = nil) { self.snapshot = snapshot; self.hold = hold; self.snapshotError = snapshotError }
    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws {}
    func disconnect() { continuations.forEach { $0.finish() }; continuations.removeAll() }
    func states() -> AsyncStream<ConnectionState> { AsyncStream { $0.yield(.ready) } }
    func events() -> AsyncStream<RemoteEvent> { subscriptions += 1; return AsyncStream { continuations.append($0) } }
    func emit(_ event: RemoteEvent) { continuations.forEach { $0.yield(event) } }
    func finishEvents() { continuations.forEach { $0.finish() }; continuations.removeAll() }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        types.append(command.type)
        if command.type == "host.capabilities.get" { return RemoteEvent(eventType: "host.capabilities.result", payload: .object(["capabilities": .array([])])) }
        guard command.type == "interaction.pending.list" else { throw TransportError.remote("unsupported_command") }
        if hold { return try await withCheckedThrowingContinuation { pending = $0 } }
        if let snapshotError { throw snapshotError }
        return response()
    }
    func release() {
        hold = false
        if let snapshotError { pending?.resume(throwing: snapshotError) } else { pending?.resume(returning: response()) }
        pending = nil
    }
    private func response() -> RemoteEvent { RemoteEvent(eventType: "interaction.pending.list.result", payload: .object(["events": .array(snapshot)])) }
}
