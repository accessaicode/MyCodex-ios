import UIKit
import UserNotifications

/// Apple push for task reminders (Cloud `/v2/notifications/apns`, ios-integration "推送注册与点击").
///
/// The computer reports "completed" and "approval" events to Cloud, which sends an alert whose
/// body is the localized key MYCODEX_TASK_COMPLETED / MYCODEX_APPROVAL_REQUIRED (custom fields
/// eventId, targetId, sessionId, kind, mode), or MYCODEX_PAIR_INVITATION with a requestId. A push
/// only says that something changed: opening it goes through the same checks as a task reminder
/// (account, target grant, connection, conversation).
@MainActor
final class PushNotifications: NSObject {
    static let shared = PushNotifications()

    /// Where opening a notification leads.
    enum Route: Equatable, Sendable {
        case notice(CloudNotice)
        case invitation(requestId: String)
    }

    /// Reads a notification's custom fields; nil for anything else.
    nonisolated static func route(from userInfo: [AnyHashable: Any]) -> Route? {
        func text(_ key: String) -> String? {
            (userInfo[key] as? String).flatMap { $0.isEmpty ? nil : $0 }
        }
        switch text("kind") {
        case "completed", "approval":
            guard let event = text("eventId"), let target = text("targetId"), let session = text("sessionId"),
                  let kind = text("kind") else { return nil }
            let mode = text("mode") == RemoteMode.office.rawValue ? RemoteMode.office.rawValue : RemoteMode.coding.rawValue
            return .notice(CloudNotice(eventId: event, targetId: target, sessionId: session, mode: mode, kind: kind))
        case "pair_invite":
            return text("requestId").map { .invitation(requestId: $0) }
        default:
            return nil
        }
    }

    /// The APNs token in the form Cloud expects: the raw bytes as lowercase hex.
    nonisolated static func hex(_ token: Data) -> String {
        token.map { String(format: "%02x", $0) }.joined()
    }

    /// Opens a route in the signed-in shell; returns false while the shell is not ready, so the
    /// route waits for `deliverPending()`.
    var open: ((Route) -> Bool)?
    /// Whether a notification about this conversation is already on screen (no banner then).
    var isShowing: ((CloudNotice) -> Bool)?

    private weak var environment: AppEnvironment?
    /// The account the app was last signed in to, to tell a sign-out or account switch from the
    /// many other environment changes.
    private var account: String?
    private var token: String?
    /// The token and session (`CloudClient.sessionKey`) Cloud currently delivers to; nil after a
    /// sign-out or opt-out.
    private var registered: (token: String, session: String)?
    private var sessionChanges: Task<Void, Never>?
    /// Cloud was told to stop (notifications turned off); asked once, not on every return.
    private var optedOut = false
    /// Changes on every sign-out and opt-out, so a registration that was in flight meanwhile is
    /// not recorded as current.
    private var generation = 0
    private var registering = false
    private var resynchronize = false
    private var pending: Route?
    private let system: PushSystem

    init(system: PushSystem = SystemPush()) {
        self.system = system
        super.init()
    }

    /// Follows the app's account so a sign-in or account switch registers this installation for
    /// the new account (Cloud moves the token to its newest recipient).
    func attach(_ environment: AppEnvironment) {
        guard self.environment !== environment else { return }
        if let previous = self.environment {
            NotificationCenter.default.removeObserver(self, name: .environmentChanged, object: previous)
        }
        self.environment = environment
        if pending != nil { environment.withdrawWake() }
        account = environment.account?.accountId
        NotificationCenter.default.addObserver(self, selector: #selector(environmentChanged), name: .environmentChanged, object: environment)
        // A new session for the same account (a password change ends all others on Cloud)
        // needs a new registration; account changes alone would miss it.
        sessionChanges?.cancel()
        let sessions = environment.cloud.sessions
        sessionChanges = Task { [weak self] in
            for await identity in await sessions.changes() {
                guard let self else { return }
                if identity == nil { await self.sessionEnded() } else { await self.synchronize() }
            }
        }
    }

    isolated deinit { sessionChanges?.cancel() }

    /// The session is gone. Cloud ends the registration with it, but a sign-out can happen
    /// without Cloud hearing of it (offline, or discarding an unreadable record): then giving up
    /// the token makes APNs refuse further pushes for it, and the next sign-in registers a fresh one.
    private func sessionEnded() async {
        guard let cloud = environment?.cloud, await cloud.signOutUnconfirmed, await cloud.sessionKey() == nil else { return }
        generation += 1
        registered = nil; token = nil
        system.removeDeliveredNotifications()
        system.unregisterForRemoteNotifications()
    }

    func isAttached(to environment: AppEnvironment?) -> Bool { environment != nil && self.environment === environment }

    @objc private func environmentChanged() {
        // Only a finished account read counts: while the app starts, "not signed in yet" is not a
        // sign-out, and a reminder tapped meanwhile must survive it.
        guard let environment, environment.accountLoaded else { return }
        let current = environment.account?.accountId
        // A reminder tapped while the app started signed out belongs to no account here.
        if current == nil { pending = nil }
        guard current != account else { return }
        let previous = account
        account = current
        guard previous != nil else { Task { await synchronize() }; return }
        // Another account's reminders and a tap waiting for the shell no longer apply.
        pending = nil
        system.removeDeliveredNotifications()
        if current == nil {
            // Cloud ends the registration with the session (see `sessionEnded` for a sign-out
            // Cloud did not hear of).
            generation += 1
            registered = nil; optedOut = false
        } else {
            Task { await synchronize() }
        }
    }

    /// Called when the signed-in shell appears and when the app returns to the foreground: asks
    /// for permission once, then keeps the APNs token and Cloud registration current. Turning
    /// notifications off in Settings removes the registration (Cloud "关闭提醒时 DELETE").
    func activate() async {
        guard environment?.signedIn == true else { return }
        var status = await system.authorizationStatus()
        if status == .notDetermined {
            _ = try? await system.requestAuthorization()
            status = await system.authorizationStatus()
        }
        guard environment?.signedIn == true else { return }
        switch status {
        case .authorized, .provisional, .ephemeral:
            system.registerForRemoteNotifications()
            await synchronize()
        case .denied:
            await unregister()
        default:
            break
        }
    }

    /// The system handed over this installation's APNs token.
    func received(token: Data) {
        guard !token.isEmpty else { return }
        self.token = Self.hex(token)
        Task { await synchronize() }
    }

    func failedToRegister(_ error: any Error) {
        Task { await Diagnostics.shared.record(stage: .lifecycle, outcome: .failed, code: .push) }
    }

    /// Registers the token for the signed-in account unless Cloud already delivers there. A
    /// token or account that changes while a registration is in flight is registered after it.
    /// A failure waits for the next foreground, token or account change instead of retrying.
    func synchronize() async {
        guard !registering else { resynchronize = true; return }
        registering = true
        defer { registering = false }
        repeat {
            resynchronize = false
            guard let token, let environment, environment.signedIn,
                  let session = await environment.cloud.sessionKey() else { return }
            if let registered, registered.token == token, registered.session == session { return }
            guard await system.authorizationStatus().allowsAlerts else { return }
            let stamp = generation
            do {
                try await environment.cloud.registerPush(token: token)
            } catch {
                await Diagnostics.shared.record(stage: .cloud, outcome: .failed, code: .push)
                return
            }
            // Recorded only if no sign-out, opt-out or new session happened meanwhile.
            if stamp == generation, await environment.cloud.sessionKey() == session {
                registered = (token, session); optedOut = false
            }
        } while resynchronize
    }

    private func unregister() async {
        guard let environment, environment.signedIn, !optedOut else { return }
        generation += 1
        registered = nil
        do {
            try await environment.cloud.unregisterPush()
            // A registration that finished meanwhile may have reached Cloud before the DELETE.
            registered = nil
            optedOut = true
        } catch {
            await Diagnostics.shared.record(stage: .cloud, outcome: .failed, code: .push)
        }
    }

    /// Opens a notification the user tapped, now or once the shell is ready.
    func handle(_ route: Route) {
        // Coming back for a reminder is no reason to open the current target; the reminder opens its own.
        environment?.withdrawWake()
        // Signed out, a reminder belongs to no account that could open it.
        if let environment, environment.accountLoaded, !environment.signedIn { pending = nil; return }
        pending = route
        deliverPending()
    }

    /// The shell is ready: a notification tapped while the app was starting opens now. One tapped
    /// in the background waits until the app is back, because no target is opened before that.
    func deliverPending() {
        guard environment?.isForeground != false, let route = pending, open?(route) == true else { return }
        pending = nil
    }

    var hasPendingRoute: Bool { pending != nil }
    var isRegistering: Bool { registering }
    var isRegistered: Bool { registered != nil }
}

extension PushNotifications: UNUserNotificationCenterDelegate {
    // The completion-handler forms, finished on the main actor: the system expects its handlers
    // on the main thread, which `nonisolated async` implementations do not guarantee.

    /// In the foreground a reminder shows as a silent banner (the app plays its own cues for the
    /// connected target), and only in Notification Center for the conversation already on screen.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        let route = Self.route(from: notification.request.content.userInfo)
        let done = MainThreadCompletion(completionHandler)
        Task { @MainActor in done.call(self.present(route)) }
    }

    func present(_ route: Route?) -> UNNotificationPresentationOptions {
        guard case .notice(let notice) = route else { return [.banner, .list] }
        NotificationCenter.default.post(name: .noticeArrived, object: nil)
        return isShowing?(notice) == true ? [.list] : [.banner, .list]
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let route = response.actionIdentifier == UNNotificationDefaultActionIdentifier
            ? Self.route(from: response.notification.request.content.userInfo) : nil
        let done = MainThreadCompletion<Void> { _ in completionHandler() }
        Task { @MainActor in
            if let route { self.handle(route) }
            done.call(())
        }
    }
}

/// Carries a system completion handler to the main actor, where it is called once.
private struct MainThreadCompletion<Value>: @unchecked Sendable {
    private let handler: (Value) -> Void
    init(_ handler: @escaping (Value) -> Void) { self.handler = handler }
    @MainActor func call(_ value: Value) { handler(value) }
}

/// The system services push needs, replaceable in tests.
@MainActor
protocol PushSystem {
    func authorizationStatus() async -> UNAuthorizationStatus
    func requestAuthorization() async throws -> Bool
    func registerForRemoteNotifications()
    func unregisterForRemoteNotifications()
    func removeDeliveredNotifications()
}

struct SystemPush: PushSystem {
    func authorizationStatus() async -> UNAuthorizationStatus {
        await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }
    func requestAuthorization() async throws -> Bool {
        try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
    }
    func registerForRemoteNotifications() { UIApplication.shared.registerForRemoteNotifications() }
    func unregisterForRemoteNotifications() { UIApplication.shared.unregisterForRemoteNotifications() }
    func removeDeliveredNotifications() { UNUserNotificationCenter.current().removeAllDeliveredNotifications() }
}

extension UNAuthorizationStatus {
    var allowsAlerts: Bool { self == .authorized || self == .provisional || self == .ephemeral }
}
