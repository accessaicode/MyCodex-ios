import UIKit
import XCTest
@testable import MyCodex

@MainActor
final class AppFoundationTests: XCTestCase {
    func testRootGatesTheShellOnAccountState() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: false)
        defer { harness.cleanup() }
        let environment = harness.environment()
        let root = RootViewController(environment: environment)
        root.loadViewIfNeeded()
        XCTAssertEqual(root.mode, .loading)
        XCTAssertNil(root.mainShell)
        await environment.start()
        XCTAssertEqual(root.mode, .signIn, "Without a session only the account forms are reachable")
        XCTAssertNil(root.mainShell)

        await environment.accountDidChange(CloudIdentity(accountId: harness.account, deviceId: harness.device, identifier: "someone@example.test"))
        XCTAssertEqual(root.mode, .main)
        let shell = try XCTUnwrap(root.mainShell)
        let navigation = shell.viewControllers?.compactMap { $0 as? UINavigationController }
        XCTAssertEqual(navigation?.count, 3)
        XCTAssertEqual(navigation?.map { $0.tabBarItem.title }, ["编程", "办公", "我的"])
        XCTAssertFalse(navigation?[0] === navigation?[1], "Each tab owns its own navigation stack")
        XCTAssertFalse(navigation?[1] === navigation?[2])

        await environment.accountDidChange(nil)
        XCTAssertEqual(root.mode, .signIn, "Signing out leaves the shell")
        XCTAssertNil(root.mainShell)
        environment.disconnect()
    }

    func testUnreadableAccountShowsUnavailableInsteadOfSignIn() async throws {
        let harness = try await EnvironmentHarness.make(signedIn: true)
        defer { harness.cleanup() }
        let environment = harness.environment()
        let root = RootViewController(environment: environment)
        root.loadViewIfNeeded()
        harness.secrets.locked = true
        await environment.start()
        XCTAssertEqual(root.mode, .unavailable, "A locked Keychain is not a signed-out account")
        harness.secrets.locked = false
        await environment.start()
        XCTAssertEqual(root.mode, .main)
        environment.disconnect()
    }
}
