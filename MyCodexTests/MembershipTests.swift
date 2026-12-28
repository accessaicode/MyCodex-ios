import UIKit
import XCTest
@testable import MyCodex

/// Cloud membership on the account page (`GET /v2/account` "membership"), as Android shows it.
@MainActor
final class MembershipTests: XCTestCase {
    func testSummaryText() {
        let shanghai = TimeZone(identifier: "Asia/Shanghai")!
        let expiry = "2027-01-09T16:30:00Z"
        XCTAssertEqual(member(active: true, expiresAt: expiry).summary(in: shanghai), "云端会员有效，到期时间：2027-01-10 00:30",
                       "Shown in the phone's time zone")
        XCTAssertEqual(member(active: true, expiresAt: "2027-01-09T16:30:00.123456Z").summary(in: shanghai), "云端会员有效，到期时间：2027-01-10 00:30",
                       "Cloud may send fractional seconds")
        XCTAssertEqual(member(active: true, expiresAt: nil).summary(in: shanghai), "云端会员有效")
        XCTAssertEqual(member(active: false, expiresAt: expiry).summary(in: shanghai), "云端会员已于 2027-01-10 00:30 到期")
        XCTAssertEqual(member(active: false, expiresAt: nil).summary(in: shanghai), "当前账号未开通云端会员")
    }

    func testAccountInfoReadsMembership() async throws {
        let fixture = try CloudFixture()
        defer { fixture.cleanup() }
        try await fixture.signIn(identifier: "someone@example.test")
        fixture.http.respond { _, _ in Self.account(membership: ["tier": "pro", "active": true, "expiresAt": "2027-01-09T16:30:00Z",
                                                                 "trialEligible": false, "enforcementEnabled": true]) }
        let info = try await fixture.client.accountInfo()
        XCTAssertEqual(info.membership, CloudMembership(tier: "pro", active: true, expiresAt: "2027-01-09T16:30:00Z",
                                                        trialEligible: false, enforcementEnabled: true))
        fixture.http.respond { _, _ in Self.account(membership: nil) }
        let older = try await fixture.client.accountInfo()
        XCTAssertNil(older.membership, "A Cloud before membership sends none")
    }

    /// The page reads Cloud when it appears and when the account changes, not on every
    /// environment change; another account's late answer never shows.
    func testAccountPageReadsOncePerVisitAndAccount() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: true)
        defer { harness.cleanup() }
        let firstToken = try XCTUnwrap(harness.session?.accessToken)
        let firstAccount = Gate()
        harness.cloud.http.respond { request, _ in
            guard request.url?.path == "/v2/account" else { return (404, Data()) }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer " + firstToken {
                await firstAccount.wait()
                return Self.account(membership: ["tier": "pro", "active": true])
            }
            return Self.account(membership: ["tier": "free", "active": false])
        }
        let environment = harness.environment()
        await environment.start()
        let page = CloudAccountViewController(environment: environment, purpose: .login)
        page.loadViewIfNeeded()
        page.beginAppearanceTransition(true, animated: false); page.endAppearanceTransition()
        let label = try XCTUnwrap(find("account.membershipInfo", in: page.view))
        await waitUntil("The first account is being read") { self.reads(harness) == 1 }
        XCTAssertTrue(label.isHidden)

        for _ in 0..<5 { NotificationCenter.default.post(name: .environmentChanged, object: environment) }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(reads(harness), 1, "Other environment changes do not ask Cloud again")

        // Another account while the first read is still running. Its stored identifier differs
        // from the one Cloud returns, so reading it also updates the session once.
        let other = try await harness.cloud.signIn(account: TestIDs.make(), device: harness.device, identifier: "other@example.test")
        await environment.accountDidChange(other.identity)
        await waitUntil("The new account's membership is shown") { label.text == "当前账号未开通云端会员" && !label.isHidden }
        await firstAccount.open()
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(label.text, "当前账号未开通云端会员", "The first account's late answer is dropped")
        XCTAssertEqual(reads(harness), 2, "Updating the stored identifier does not read again")

        // Visiting the page again reads once more (membership may have been bought elsewhere).
        page.beginAppearanceTransition(true, animated: false); page.endAppearanceTransition()
        await waitUntil("Read on the next visit") { self.reads(harness) == 3 }
        environment.disconnect()
    }

    func testMembershipDenialWaitsForRenewalAndRestoresOnlySelectedTarget() async throws {
        let denied = ScriptedConnection(connectError: TransportError.cloud(403, "membership_required"))
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [denied, ScriptedConnection()])
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        await waitUntil { environment.membershipNotice != nil }
        let selected = try XCTUnwrap(environment.binding?.id)
        XCTAssertTrue(environment.stateText.contains("云端会员"))
        harness.cloud.http.respond { _, _ in Self.account(membership: ["active": false, "enforcementEnabled": true,
                                                                        "expiresAt": "2026-01-01T00:00:00Z"]) }
        _ = try await environment.accountInfo()
        XCTAssertTrue(environment.stateText.contains("已到期"))
        XCTAssertEqual(harness.connections.count, 1)
        harness.cloud.http.respond { request, _ in
            guard request.url?.path == "/v2/account" else { return (404, Data()) }
            return Self.account(membership: ["active": true, "enforcementEnabled": true])
        }
        _ = try await environment.accountInfo()
        await waitUntil { environment.isReady }
        _ = try await environment.accountInfo()
        XCTAssertNil(environment.membershipNotice)
        XCTAssertEqual(environment.binding?.id, selected)
        XCTAssertEqual(harness.connections.count, 2)
    }

    func testFreeAccountAndEnforcementChangeRespectExplicitDisconnect() async throws {
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [
            ScriptedConnection(connectError: CloudError(status: 403, code: "membership_required"))])
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        await waitUntil { environment.membershipNotice != nil }
        harness.cloud.http.respond { _, _ in Self.account(membership: ["active": false, "enforcementEnabled": true]) }
        _ = try await environment.accountInfo()
        XCTAssertTrue(environment.membershipNotice?.contains("未开通") == true)
        XCTAssertNil(environment.membershipFailure(CloudError(status: 403, code: "forbidden")))
        environment.disconnect()
        harness.cloud.http.respond { _, _ in Self.account(membership: ["active": false, "enforcementEnabled": false]) }
        _ = try await environment.accountInfo()
        XCTAssertNil(environment.membershipNotice)
        XCTAssertEqual(environment.stateText, "已断开")
        XCTAssertEqual(harness.connections.count, 1)
    }

    func testDeniedSwitchRenewsOnlyOriginalNotCandidate() async throws {
        let denied = ScriptedConnection(connectError: TransportError.cloud(403, "membership_required"))
        let restored = ScriptedConnection()
        let harness = try await EnvironmentHarness.make(bindingCount: 1, connections: [ScriptedConnection(), denied, restored])
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        await waitUntil { environment.isReady }
        let previous = try XCTUnwrap(environment.binding)
        let failure = await environment.connect(to: harness.cloud.target())
        XCTAssertEqual(failure, environment.membershipNotice)
        XCTAssertNotNil(failure)
        XCTAssertEqual(environment.binding, previous)
        XCTAssertEqual(harness.connections.count, 2)
        harness.cloud.http.respond { request, _ in
            guard request.url?.path == "/v2/account" else { return (404, Data()) }
            return Self.account(membership: ["active": true, "enforcementEnabled": true])
        }
        _ = try await environment.accountInfo()
        await waitUntil { environment.isReady }
        let connected = await restored.connected
        XCTAssertEqual(connected, [previous.id])
        let stored = try await harness.registry.snapshot()
        XCTAssertEqual(stored.selectedBinding, previous)
    }

    func testLateInactiveReadExplainsDenialAndRenewalWithoutSelectionDoesNotConnect() async throws {
        let harness = try await EnvironmentHarness.make()
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        let gate = Gate()
        harness.cloud.http.respond { _, _ in
            await gate.wait()
            return Self.account(membership: ["active": false, "expiresAt": "2026-01-01T00:00:00Z", "enforcementEnabled": true])
        }
        let read = Task { try await environment.accountInfo() }
        await waitUntil { self.reads(harness) == 1 }
        XCTAssertNotNil(environment.membershipFailure(CloudError(status: 403, code: "membership_required")))
        await gate.open()
        _ = try await read.value
        XCTAssertTrue(environment.membershipNotice?.contains("已到期") == true)
        harness.cloud.http.respond { _, _ in Self.account(membership: ["active": true, "enforcementEnabled": true]) }
        _ = try await environment.accountInfo()
        XCTAssertNil(environment.membershipNotice)
        XCTAssertNil(environment.binding)
        XCTAssertEqual(harness.connections.count, 0)
    }

    func testSuccessfulRefreshSurvivesLaterFailureButNotLaterSuccess() async throws {
        let harness = try await EnvironmentHarness.make()
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        for newerSucceeded in [false, true] {
            let gate = Gate()
            let before = reads(harness)
            harness.cloud.http.respond { _, attempt in
                if attempt == before {
                    await gate.wait()
                    return Self.account(membership: ["active": false, "enforcementEnabled": true])
                }
                if newerSucceeded { return Self.account(membership: ["active": true, "enforcementEnabled": true]) }
                return (503, Data())
            }
            let first = Task { try await environment.accountInfo() }
            await waitUntil { self.reads(harness) == before + 1 }
            let later = try? await environment.accountInfo()
            XCTAssertEqual(later != nil, newerSucceeded)
            await gate.open()
            _ = try await first.value
            XCTAssertEqual(environment.membership?.active, newerSucceeded)
            XCTAssertEqual(environment.membershipNotice == nil, newerSucceeded)
        }
    }

    func testLateAccountInfoCannotReachAnotherLogin() async throws {
        let harness = try await EnvironmentHarness.make()
        let environment = harness.environment()
        defer { environment.disconnect(); harness.cleanup() }
        await environment.start()
        let gate = Gate()
        harness.cloud.http.respond { _, _ in
            await gate.wait()
            return Self.account(membership: ["active": false, "enforcementEnabled": true])
        }
        let read = Task { try await environment.accountInfo() }
        await waitUntil { self.reads(harness) == 1 }
        let other = try await harness.cloud.signIn(account: TestIDs.make(), device: harness.device)
        await environment.accountDidChange(other.identity)
        await gate.open()
        do {
            _ = try await read.value
            XCTFail("An old account's contact details must not be returned")
        } catch is CancellationError {}
        XCTAssertNil(environment.membershipNotice)
        XCTAssertNil(environment.membership)
    }

    private func member(active: Bool, expiresAt: String?) -> CloudMembership {
        CloudMembership(tier: active ? "pro" : "free", active: active, expiresAt: expiresAt, trialEligible: false, enforcementEnabled: true)
    }

    private nonisolated static func account(membership: [String: Any]?) -> (Int, Data) {
        var body: [String: Any] = ["email": "someone@example.test", "phone": "", "hasPassword": true]
        if let membership { body["membership"] = membership }
        return (200, (try? JSONSerialization.data(withJSONObject: body)) ?? Data())
    }

    private func reads(_ harness: EnvironmentHarness) -> Int { harness.cloud.http.requests("GET", "/v2/account").count }

    private func find(_ identifier: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.accessibilityIdentifier == identifier { return label }
        for child in view.subviews { if let found = find(identifier, in: child) { return found } }
        return nil
    }
}

/// Holds a scripted Cloud answer until the test opens it.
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
