import Foundation
import XCTest
@testable import MyCodex

/// Real TLS against the isolated loopback fixture (`scripts/tls-fixture.py`). Cloud v2 and the
/// relay use the system trust policy with no app pin, so the fixture's self-signed, expired and
/// not-yet-valid certificates must all be refused. This target-only entry point never changes the
/// production transport's trust policy. Skipped when the fixture is not configured.
@MainActor
final class TransportTLSIntegrationTests: XCTestCase {
    func testCloudHTTPRefusesUntrustedCurrentExpiredAndFutureCertificates() async throws {
        let config = try FixtureConfiguration.load()
        for origin in [config.origin, config.expiredOrigin, config.futureOrigin] {
            do {
                _ = try await SystemCloudHTTP().send(URLRequest(url: origin.appendingPathComponent("v1/probe")))
                XCTFail("An untrusted certificate was accepted for \(origin)")
            } catch let error as URLError {
                XCTAssertTrue(Self.trustCodes.contains(error.code), "\(error.code)")
            }
        }
    }

    func testCloudClientNeverSignsInOverUntrustedTLS() async throws {
        let config = try FixtureConfiguration.load()
        let secrets = MemorySecrets()
        let client = CloudClient(configuration: try CloudConfiguration(origin: config.origin.absoluteString, environment: "production"),
                                 identity: DeviceIdentity(store: secrets), sessions: CloudSessionStore(store: secrets),
                                 http: SystemCloudHTTP(), pins: secrets, defaultsSuite: "com.mycodex.mobile.tests.tls." + UUID().uuidString)
        do { _ = try await client.requestCode(identifier: "someone@example.test", purpose: "login"); XCTFail("Untrusted TLS must fail") }
        catch { XCTAssertEqual(error as? CloudError, .network) }
        XCTAssertTrue(secrets.contents.isEmpty, "Nothing is stored after a refused connection")
    }

    func testRelayWebSocketRefusesUntrustedCertificatesAsTrustFailure() async throws {
        let config = try FixtureConfiguration.load()
        for origin in [config.origin, config.expiredOrigin, config.futureOrigin] {
            var components = try XCTUnwrap(URLComponents(url: origin, resolvingAgainstBaseURL: false))
            components.scheme = "wss"; components.path = "/v2/ws"
            let socket = try RelayWebSocket.open(RelayTicket(url: try XCTUnwrap(components.url), token: "synthetic-tls-test-only"))
            do {
                _ = try await socket.receive()
                XCTFail("WebSocket accepted an untrusted certificate at \(origin)")
            } catch { XCTAssertEqual(error as? TransportError, .trustFailure) }
            await socket.close()
        }
    }

    func testCancellationAfterTLSRejectionIsReportedAsCancellation() async throws {
        let config = try FixtureConfiguration.load()
        let http = SystemCloudHTTP()
        do { _ = try await http.send(URLRequest(url: config.origin.appendingPathComponent("v1/probe"))); XCTFail() }
        catch { XCTAssertTrue(error is URLError) }
        // The new transfer is cancelled before it starts; the earlier TLS decision must not leak.
        let secrets = MemorySecrets()
        let client = CloudClient(configuration: try CloudConfiguration(origin: config.origin.absoluteString, environment: "production"),
                                 identity: DeviceIdentity(store: secrets), sessions: CloudSessionStore(store: secrets),
                                 http: http, pins: secrets, defaultsSuite: "com.mycodex.mobile.tests.tls." + UUID().uuidString)
        let request = Task { try await client.requestCode(identifier: "someone@example.test", purpose: "login") }
        request.cancel()
        do { _ = try await request.value; XCTFail("A cancelled transfer must not succeed") }
        catch { XCTAssertTrue(error is CancellationError, "\(error)") }
    }

    private static let trustCodes: Set<URLError.Code> = [.serverCertificateUntrusted, .serverCertificateHasUnknownRoot, .serverCertificateHasBadDate,
                                                         .serverCertificateNotYetValid, .secureConnectionFailed, .clientCertificateRejected]
}

private struct FixtureConfiguration: Decodable {
    let schemaVersion: Int
    let origin: URL
    let pinHex: String
    let expiredOrigin: URL
    let expiredPinHex: String
    let futureOrigin: URL
    let futurePinHex: String

    static func load() throws -> FixtureConfiguration {
        guard let raw = ProcessInfo.processInfo.environment["MYCODEX_TLS_FIXTURE_JSON"], !raw.isEmpty else {
            throw XCTSkip("The loopback TLS fixture is not running/configured for this test invocation.")
        }
        guard raw.utf8.count < 4096 else { throw TransportError.invalidEndpoint }
        let config = try JSONDecoder().decode(Self.self, from: Data(raw.utf8))
        guard config.schemaVersion == 1 else { throw TransportError.invalidEndpoint }
        let origins: [URL] = [config.origin, config.expiredOrigin, config.futureOrigin]
        // The fixture still publishes certificate fingerprints; v2 ignores them because nothing is pinned.
        let fingerprints: [String] = [config.pinHex, config.expiredPinHex, config.futurePinHex]
        guard origins.allSatisfy(isLoopbackOrigin), fingerprints.allSatisfy(isFingerprint) else {
            throw TransportError.invalidEndpoint
        }
        return config
    }

    private static func isLoopbackOrigin(_ url: URL) -> Bool {
        guard url.scheme == "https", url.host == "127.0.0.1", url.port != nil else { return false }
        guard url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return url.path.isEmpty || url.path == "/"
    }

    private static func isFingerprint(_ value: String) -> Bool {
        value.utf8.count == 64 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
