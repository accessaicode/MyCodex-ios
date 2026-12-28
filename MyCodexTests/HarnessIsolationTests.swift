#if DEBUG
import Foundation
import UIKit
import XCTest
@testable import MyCodex

/// The Debug-only UI fixture must stay inside injected storage, a fixture Cloud endpoint and a
/// fixture connection: it can never reach a real Cloud, relay, Keychain item or user default.
@MainActor
final class HarnessIsolationTests: XCTestCase {
    func testFixturePreferencesAndDiagnosticsUseInjectedStorage() async throws {
        let fixture = try makeStorage()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite); try? FileManager.default.removeItem(at: fixture.directory) }
        let keys = ["appearance", "sound.turnCompleted"]
        let original = keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }
        let environment = try await UIHarness.environment(defaults: fixture.defaults, diagnosticsDirectory: fixture.directory)
        environment.preferences.appearance = "dark"
        environment.preferences.completionSound = false
        XCTAssertEqual(fixture.defaults.string(forKey: "appearance"), "dark")
        XCTAssertEqual(fixture.defaults.object(forKey: "sound.turnCompleted") as? Bool, false)
        XCTAssertEqual(keys.map { UserDefaults.standard.object(forKey: $0) as? NSObject }, original)
        await environment.diagnostics.record(stage: .cloud, outcome: .failed, code: .cloud)
        let files = try FileManager.default.contentsOfDirectory(at: fixture.directory, includingPropertiesForKeys: nil)
        XCTAssertEqual(files.filter { $0.pathExtension == "jsonl" }.count, 1)
        let exported = try await environment.diagnostics.export()
        let content = try String(contentsOf: exported, encoding: .utf8)
        XCTAssertTrue(content.contains("\"cloud\""))
        XCTAssertFalse(content.contains("fixture.invalid"))
        XCTAssertFalse(content.contains("fixture-token"))
        await environment.diagnostics.removeExport(exported)
    }

    func testFixtureSignsInToFixtureCloudOnlyAndConnectsThroughFixtureConnection() async throws {
        let fixture = try makeStorage()
        defer { fixture.defaults.removePersistentDomain(forName: fixture.suite); try? FileManager.default.removeItem(at: fixture.directory) }
        let production = KeychainSecretStore()
        let productionSession = try? production.read(account: CloudSessionStore.account)
        let productionTargets = try? production.read(account: DeviceRegistry.account)
        let environment = try await UIHarness.environment(defaults: fixture.defaults, diagnosticsDirectory: fixture.directory)
        defer { environment.disconnect() }
        XCTAssertEqual(environment.cloud.configuration.origin.host, "fixture.invalid")
        XCTAssertEqual(environment.cloud.configuration.environment, "production")
        await environment.start()
        await waitUntil { environment.isReady }
        XCTAssertTrue(environment.signedIn)
        let binding = try XCTUnwrap(environment.binding)
        XCTAssertEqual(binding.tenantId, environment.account?.accountId)
        XCTAssertEqual(environment.bindings, [binding])
        let targets = try await environment.cloud.targets()
        XCTAssertEqual(targets.map(\.id), [binding.hostId])
        // The fixture Cloud never issues a relay ticket, so nothing can open a real socket.
        do { _ = try await environment.cloud.ticket(for: binding); XCTFail("Fixture must not issue relay tickets") }
        catch { XCTAssertEqual(error as? CloudError, .invalidResponse) }
        let capabilities = try await environment.makeContext().gateway.request(RemoteCommand(type: "host.capabilities.get"))
        XCTAssertEqual(capabilities.eventType, "host.capabilities.result")
        XCTAssertEqual(try? production.read(account: CloudSessionStore.account), productionSession, "The production Keychain session is untouched")
        XCTAssertEqual(try? production.read(account: DeviceRegistry.account), productionTargets)
    }

    private func makeStorage() throws -> (suite: String, defaults: UserDefaults, directory: URL) {
        let suite = "com.mycodex.mobile.harness-test." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MyCodex-HarnessTest-" + UUID().uuidString)
        return (suite, defaults, directory)
    }
}
#endif
