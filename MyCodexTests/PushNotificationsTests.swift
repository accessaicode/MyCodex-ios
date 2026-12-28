import UIKit
import UserNotifications
import XCTest
@testable import MyCodex

/// Apple push for task reminders (Cloud `/v2/notifications/apns`): reading a notification's
/// fields, Cloud registration across permission, token and account changes, and opening a tapped
/// reminder once the signed-in shell exists.
@MainActor
final class PushNotificationsTests: XCTestCase {
    private nonisolated static let path = "/v2/notifications/apns"
    /// APNs tokens are 32 bytes; Cloud accepts 32–512 hex characters.
    private static let tokenA = Data((0..<32).map { UInt8($0) })
    private static let tokenB = Data((0..<32).map { UInt8(255 - $0) })

    func testReadsTaskReminderAndInvitationFields() {
        let completed: [AnyHashable: Any] = ["eventId": "e1", "targetId": "t1", "sessionId": "s1", "kind": "completed", "mode": "office",
                                             "aps": ["alert": ["loc-key": "MYCODEX_TASK_COMPLETED"]]]
        XCTAssertEqual(PushNotifications.route(from: completed),
                       .notice(CloudNotice(eventId: "e1", targetId: "t1", sessionId: "s1", mode: "office", kind: "completed")))
        let approval: [AnyHashable: Any] = ["eventId": "e2", "targetId": "t1", "sessionId": "s2", "kind": "approval"]
        XCTAssertEqual(PushNotifications.route(from: approval),
                       .notice(CloudNotice(eventId: "e2", targetId: "t1", sessionId: "s2", mode: "coding", kind: "approval")),
                       "A missing mode is coding, as Cloud's default")
        XCTAssertEqual(PushNotifications.route(from: ["kind": "pair_invite", "requestId": "r1"]), .invitation(requestId: "r1"))
        XCTAssertNil(PushNotifications.route(from: ["kind": "completed", "targetId": "t1", "sessionId": "s1"]), "No event ID")
        XCTAssertNil(PushNotifications.route(from: ["kind": "pair_invite"]))
        XCTAssertNil(PushNotifications.route(from: ["kind": "other", "eventId": "e", "targetId": "t", "sessionId": "s"]))
        XCTAssertNil(PushNotifications.route(from: [:]))
    }

    func testTokenIsLowercaseHex() {
        XCTAssertEqual(PushNotifications.hex(Data([0x0a, 0xff, 0x00, 0x7b])), "0aff007b")
        XCTAssertEqual(PushNotifications.hex(Self.tokenA).count, 64)
    }

    func testCloudRegistrationRequests() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        let session = try await fixture.signIn()
        fixture.http.respond { _, _ in (204, Data()) }
        let token = PushNotifications.hex(Self.tokenA)
        try await fixture.client.registerPush(token: token)
        try await fixture.client.unregisterPush()
        let put = try XCTUnwrap(fixture.http.requests("PUT", Self.path).first)
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)
        let body = try JSONDecoder().decode(JSONValue.self, from: XCTUnwrap(put.httpBody))
        XCTAssertEqual(body, .object(["token": .string(token)]), "Cloud rejects unknown fields")
        let delete = try XCTUnwrap(fixture.http.requests("DELETE", Self.path).first)
        XCTAssertEqual(delete.value(forHTTPHeaderField: "Authorization"), "Bearer " + session.accessToken)
    }

    func testAsksOnceRegistersOnceAndAgainForAnotherAccount() async throws {
        let (harness, environment) = try await signedIn()
        let system = FakePushSystem(status: .notDetermined)
        let push = PushNotifications(system: system)
        push.attach(environment)
        await push.activate()
        XCTAssertEqual(system.requests, 1, "Permission is asked when the signed-in shell first appears")
        XCTAssertEqual(system.registrations, 1)

        push.received(token: Self.tokenA)
        await waitUntil("Cloud gets the token") { self.puts(harness).count == 1 }
        push.received(token: Self.tokenA)
        await push.activate()
        await push.synchronize()
        NotificationCenter.default.post(name: .environmentChanged, object: environment)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(system.requests, 1, "Asked only once")
        XCTAssertEqual(puts(harness), [PushNotifications.hex(Self.tokenA)], "The same token and account are not registered again")

        // A new token from the system replaces the old one.
        push.received(token: Self.tokenB)
        await waitUntil("The new token registers") { self.puts(harness).count == 2 }

        // Another account on this phone: Cloud moves the token to it.
        let other = try await harness.cloud.signIn(account: TestIDs.make(), device: harness.device)
        await environment.accountDidChange(CloudIdentity(accountId: other.accountId, deviceId: other.deviceId, identifier: other.identifier))
        await waitUntil("The new account registers") { self.puts(harness).count == 3 }
        XCTAssertEqual(system.removals, 1, "The previous account's delivered reminders are removed")
        XCTAssertEqual(system.unregistrations, 0, "Switching accounts keeps the APNs token")
    }

    func testAReminderInTheForegroundRefreshesTheReminders() {
        let push = PushNotifications(system: FakePushSystem(status: .authorized))
        let shown = CloudNotice(eventId: "e", targetId: "t", sessionId: "shown", mode: "coding", kind: "completed")
        push.isShowing = { $0.sessionId == "shown" }
        let other = CloudNotice(eventId: "f", targetId: "t", sessionId: "other", mode: "coding", kind: "completed")
        let cases: [(CloudNotice, UNNotificationPresentationOptions)] = [(shown, [.list]), (other, [.banner, .list])]
        for (notice, options) in cases {
            let arrived = expectation(forNotification: .noticeArrived, object: nil)
            XCTAssertEqual(push.present(.notice(notice)), options)
            wait(for: [arrived], timeout: 1)
        }
        let none = expectation(forNotification: .noticeArrived, object: nil); none.isInverted = true
        XCTAssertEqual(push.present(nil), [.banner, .list])
        wait(for: [none], timeout: 0.1)
    }

    func testTurningNotificationsOffInSettingsUnregistersOnce() async throws {
        let (harness, environment) = try await signedIn()
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        await push.activate()
        push.received(token: Self.tokenA)
        await waitUntil("Registered") { self.puts(harness).count == 1 }
        system.status = .denied
        await push.activate()
        await push.activate()
        XCTAssertEqual(harness.cloud.http.requests("DELETE", Self.path).count, 1, "Told once, not on every return")
        push.received(token: Self.tokenA)
        await push.synchronize()
        XCTAssertEqual(puts(harness).count, 1, "No registration while notifications are off")
        // Allowed again later: the same token registers again.
        system.status = .authorized
        await push.activate()
        await waitUntil("Registered again") { self.puts(harness).count == 2 }
    }

    /// A registration still in flight when notifications are turned off is not recorded as current.
    func testOptOutDuringARegistrationWins() async throws {
        let (harness, environment) = try await signedIn()
        let gate = Gate()
        harness.cloud.http.respond { request, _ in
            if request.httpMethod == "PUT" { await gate.wait() }
            return (204, Data())
        }
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        push.received(token: Self.tokenA)
        await waitUntil("Registration sent") { self.puts(harness).count == 1 }
        system.status = .denied
        await push.activate()
        XCTAssertEqual(harness.cloud.http.requests("DELETE", Self.path).count, 1)
        await gate.open()
        await waitUntil("The late PUT answer arrived") { !push.isRegistering }
        XCTAssertFalse(push.isRegistered, "A registration that finished after the opt-out is not current")
        await push.activate()
        XCTAssertEqual(harness.cloud.http.requests("DELETE", Self.path).count, 1, "The late PUT answer did not undo the opt-out")
        system.status = .authorized
        await push.activate()
        await waitUntil("Allowed again: registered again") { self.puts(harness).count == 2 }
    }

    func testASignOutCloudNeverHeardOfGivesUpTheToken() async throws {
        let (harness, environment) = try await signedIn(logoutStatus: 503)
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        push.received(token: Self.tokenA)
        await waitUntil("Registered") { self.puts(harness).count == 1 }
        try await environment.logout()
        await waitUntil("APNs stops delivering to the old session's token") { system.unregistrations == 1 }
        XCTAssertGreaterThanOrEqual(system.removals, 1, "The account's delivered reminders are removed")
        push.handle(.invitation(requestId: "r"))
        XCTAssertFalse(push.hasPendingRoute, "A reminder tapped while signed out opens nothing later")

        // Signing in again registers the fresh token the system hands over.
        let again = try await harness.cloud.signIn(account: harness.account, device: harness.device)
        await environment.accountDidChange(again.identity)
        await push.activate()
        await settle()
        XCTAssertEqual(puts(harness), [PushNotifications.hex(Self.tokenA)], "The given-up token is not registered again")
        push.received(token: Self.tokenB)
        await waitUntil("The new session registers") { self.puts(harness).count == 2 }
        await settle()
        XCTAssertEqual(puts(harness), [PushNotifications.hex(Self.tokenA), PushNotifications.hex(Self.tokenB)])
    }

    func testDiscardingAnUnreadableAccountGivesUpTheToken() async throws {
        let (harness, environment) = try await signedIn()
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        push.received(token: Self.tokenA)
        await waitUntil("Registered") { self.puts(harness).count == 1 }
        await environment.discardUnreadableAccount()
        await waitUntil("Cloud never heard of it: the token is given up") { system.unregistrations == 1 }
    }

    func testAConfirmedSignOutKeepsTheTokenForTheNextSignIn() async throws {
        try await confirmedSignOutKeepsTheToken(logoutStatus: 204)
    }

    /// Cloud answering the sign-out with 401 no longer holds the session either.
    func testASignOutAnsweredWith401KeepsTheToken() async throws {
        try await confirmedSignOutKeepsTheToken(logoutStatus: 401)
    }

    private func confirmedSignOutKeepsTheToken(logoutStatus: Int) async throws {
        let (harness, environment) = try await signedIn(logoutStatus: logoutStatus)
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        push.received(token: Self.tokenA)
        await waitUntil("Registered") { self.puts(harness).count == 1 }
        try await environment.logout()
        XCTAssertEqual(harness.cloud.http.requests("POST", "/v2/auth/logout").count, 1)
        let unconfirmed = await environment.cloud.signOutUnconfirmed
        XCTAssertFalse(unconfirmed)
        XCTAssertEqual(system.removals, 1)
        await settle()
        XCTAssertEqual(system.unregistrations, 0, "Cloud ended the registration with the session")
        let again = try await harness.cloud.signIn(account: harness.account, device: harness.device)
        await environment.accountDidChange(again.identity)
        await waitUntil("The same token registers for the new session") { self.puts(harness).count == 2 }
        await settle()
        XCTAssertEqual(puts(harness), [PushNotifications.hex(Self.tokenA), PushNotifications.hex(Self.tokenA)], "Once per session")
    }

    /// Changing the password ends every other session on Cloud, the registration's included.
    func testANewSessionForTheSameAccountRegistersAgain() async throws {
        let (harness, environment) = try await signedIn()
        let push = PushNotifications(system: FakePushSystem(status: .authorized))
        push.attach(environment)
        push.received(token: Self.tokenA)
        await waitUntil("Registered") { self.puts(harness).count == 1 }
        let renewed = try await harness.cloud.signIn(account: harness.account, device: harness.device)
        await waitUntil("The new session registers") { self.puts(harness).count == 2 }
        XCTAssertEqual(harness.cloud.http.requests("PUT", Self.path).last?.value(forHTTPHeaderField: "Authorization"),
                       "Bearer " + renewed.accessToken)
        XCTAssertEqual(environment.account?.accountId, harness.account)
    }

    func testNothingHappensWhileSignedOut() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: false)
        defer { harness.cleanup() }
        let environment = harness.environment()
        await environment.start()
        let system = FakePushSystem(status: .notDetermined)
        let push = PushNotifications(system: system)
        push.attach(environment)
        await push.activate()
        XCTAssertEqual(system.requests, 0, "No permission prompt on the sign-in page")
        XCTAssertEqual(system.registrations, 0)
        push.received(token: Self.tokenA)
        await push.synchronize()
        XCTAssertTrue(puts(harness).isEmpty)
    }

    func testATappedReminderWaitsForTheShell() {
        let push = PushNotifications(system: FakePushSystem(status: .authorized))
        let notice = CloudNotice(eventId: "e", targetId: "t", sessionId: "s", mode: "coding", kind: "completed")
        push.handle(.notice(notice))
        XCTAssertTrue(push.hasPendingRoute, "Tapped while the app was starting")
        var ready = false
        var opened: [PushNotifications.Route] = []
        push.open = { route in
            guard ready else { return false }
            opened.append(route); return true
        }
        push.deliverPending()
        XCTAssertTrue(opened.isEmpty, "Not before the shell is ready")
        ready = true
        push.deliverPending()
        XCTAssertEqual(opened, [.notice(notice)])
        XCTAssertFalse(push.hasPendingRoute)
        push.handle(.invitation(requestId: "r"))
        XCTAssertEqual(opened.last, .invitation(requestId: "r"), "With the shell ready it opens at once")
    }

    /// Cold launch from a tapped invitation: the shell is created after the account and targets
    /// were read, and the invitation still opens My Computers.
    func testAnInvitationTappedDuringLaunchOpensMyComputers() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: true, bindingCount: 1)
        defer { harness.cleanup() }
        harness.cloud.http.respond { _, _ in (404, Data()) }
        let environment = harness.environment()
        let push = PushNotifications(system: FakePushSystem(status: .denied))
        push.attach(environment)
        push.handle(.invitation(requestId: "r"))
        let root = RootViewController(environment: environment, push: push)
        let window = try sceneWindow()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; environment.disconnect() }
        await environment.start()
        await waitUntil("The invitation opened") { !push.hasPendingRoute }
        let shell = try XCTUnwrap(root.mainShell)
        await waitUntil("My Computers is on top") { shell.currentNavigation?.topViewController is MyComputersViewController }
    }

    func testDirectAccountChangeWaitsForNewTargetsBeforeLanding() async throws {
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [ScriptedConnection()])
        defer { harness.cleanup() }
        let environment = harness.environment()
        let push = PushNotifications(system: FakePushSystem(status: .denied))
        push.attach(environment)
        let root = RootViewController(environment: environment, push: push)
        let window = try sceneWindow()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; environment.disconnect() }
        await environment.start()
        await waitUntil { environment.isReady }
        let original = try XCTUnwrap(root.mainShell)
        let other = try await harness.cloud.signIn(account: TestIDs.make(), device: harness.device)
        await environment.accountDidChange(other.identity)
        await waitUntil { root.mainShell?.currentNavigation?.topViewController is MyComputersViewController }
        XCTAssertFalse(original === root.mainShell)
        XCTAssertNil(environment.binding)
    }

    /// The signed-in shell asks again after a sign-out and sign-in in the same process.
    func testSigningInAgainActivatesPushAgain() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: true, bindingCount: 1)
        defer { harness.cleanup() }
        harness.cloud.http.respond { request, _ in
            request.url?.path == Self.path || request.url?.path == "/v2/auth/logout" ? (204, Data()) : (404, Data())
        }
        let environment = harness.environment()
        let system = FakePushSystem(status: .authorized)
        let push = PushNotifications(system: system)
        push.attach(environment)
        let root = RootViewController(environment: environment, push: push)
        let window = try sceneWindow()
        window.rootViewController = root
        window.makeKeyAndVisible()
        defer { window.isHidden = true; environment.disconnect() }
        await environment.start()
        await waitUntil("Activated for the first sign-in") { system.registrations == 1 }
        try await environment.logout()
        XCTAssertEqual(root.mode, .signIn)
        let again = try await harness.cloud.signIn(account: harness.account, device: harness.device)
        await environment.accountDidChange(again.identity)
        XCTAssertEqual(root.mode, .main)
        await waitUntil("Activated again") { system.registrations == 2 }
    }

    // MARK: Helpers

    /// Lets queued main-actor tasks and session-change events run.
    private func settle() async {
        for _ in 0..<10 { await Task.yield(); try? await Task.sleep(for: .milliseconds(5)) }
    }

    private func puts(_ harness: EnvironmentHarness) -> [String] {
        harness.cloud.http.requests("PUT", Self.path).compactMap { request in
            request.httpBody.flatMap { try? JSONDecoder().decode(JSONValue.self, from: $0) }?["token"].stringValue
        }
    }

    private func signedIn(logoutStatus: Int = 204) async throws -> (EnvironmentHarness, AppEnvironment) {
        let harness = try await EnvironmentHarness.make(signedIn: true)
        addTeardownBlock { await harness.cleanup() }
        harness.cloud.http.respond { request, _ in
            switch request.url?.path {
            case Self.path: (204, Data())
            case "/v2/auth/logout": (logoutStatus, Data())
            default: (404, Data())
            }
        }
        let environment = harness.environment()
        await environment.start()
        await waitUntil("Signed in") { environment.account != nil }
        return (harness, environment)
    }

    private func sceneWindow() throws -> UIWindow {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = try XCTUnwrap(scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        return window
    }
}

@MainActor
private final class FakePushSystem: PushSystem {
    var status: UNAuthorizationStatus
    private(set) var requests = 0
    private(set) var registrations = 0
    private(set) var unregistrations = 0
    private(set) var removals = 0
    init(status: UNAuthorizationStatus) { self.status = status }
    func authorizationStatus() async -> UNAuthorizationStatus { status }
    func requestAuthorization() async throws -> Bool {
        requests += 1
        status = .authorized
        return true
    }
    func registerForRemoteNotifications() { registrations += 1 }
    func unregisterForRemoteNotifications() { unregistrations += 1 }
    func removeDeliveredNotifications() { removals += 1 }
}

/// Holds Cloud's answer until the test opens it.
private actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}
