import XCTest
@testable import MyCodex

/// Android `ProviderUsageTest`: the third-party quota of an API configuration on 模型账号与用量.
@MainActor
final class ProviderUsageTests: XCTestCase {
    private let shanghai = TimeZone(identifier: "Asia/Shanghai")!

    func testApiProviderShowsExactAmountsWithoutOfficialAccountPlaceholders() async throws {
        let data = try await load(ready([.object(["planName": .string("按量套餐"), "remaining": .string("0"),
            "used": .string("12.34567890123456789"), "total": .string("12.34567890123456789"), "unit": .string("USD")])]))
        XCTAssertEqual(UserCenterText.detailLines(data, timeZone: shanghai), [
            "提供商：大肥鱼", "方案：按量套餐", "剩余额度：0 USD", "已用额度：12.34567890123456789 USD",
            "总额度：12.34567890123456789 USD", "更新时间：2026-12-07 20:30:00"])
        XCTAssertEqual(UserCenterText.statusText(data), "刷新完成")
    }

    func testAbsentAmountsStayAbsentAndInvalidPlansDoNotShowTheirAmounts() async throws {
        let lines = UserCenterText.detailLines(try await load(ready([
            .object(["planName": .string("余额"), "remaining": .string("-1.25"), "unit": .string("CNY")]),
            .object(["planName": .string("过期套餐"), "isValid": .bool(false), "remaining": .string("999")]),
            .object(["planName": .string("未提供数值")])])))
        XCTAssertTrue(lines.contains("剩余额度：-1.25 CNY"))
        XCTAssertTrue(lines.contains("额度状态：不可用"))
        XCTAssertTrue(lines.contains("未提供额度数值。"))
        XCTAssertFalse(lines.contains { $0.contains("999") || $0.hasPrefix("总额度") || $0.hasPrefix("已用额度") })
    }

    /// Windows writes `DateTime.ToString("o")` (seven fractional digits) and names the provider
    /// even when its query failed.
    func testWindowsTimestampsAndFailedQueriesKeepTheProviderName() async throws {
        var value = ready([])
        value = value.merging(["queriedAtUtc": .string("2026-12-07T12:30:00.1234567Z")])
        let loaded = try await load(value)
        XCTAssertEqual(UserCenterText.detailLines(loaded, timeZone: shanghai),
                       ["提供商：大肥鱼", "提供商未返回额度信息。", "更新时间：2026-12-07 20:30:00"])
        let failed = try await load(.object(["status": .string("disabled"), "providerName": .string("大肥鱼")]))
        XCTAssertEqual(UserCenterText.detailLines(failed), ["提供商：大肥鱼", "此提供商未启用额度查询，请在电脑认证中心开启。"])
        XCTAssertEqual(UserCenterText.statusText(failed), "此提供商未启用额度查询，请在电脑认证中心开启。")
    }

    func testOldWindowsExplainsThatAnUpdateIsRequired() async throws {
        let data = try await load(nil)
        XCTAssertEqual(UserCenterText.detailLines(data), ["Windows 端尚未支持三方额度，请先更新 Windows 版 MyCodex。"])
        XCTAssertEqual(UserCenterText.statusText(data), "Windows 端尚未支持三方额度，请先更新 Windows 版 MyCodex。")
    }

    func testEveryFailureHasAnActionableStatusInsteadOfSuccessfulRefresh() async throws {
        for status in ["backend_unsupported", "no_provider", "not_configured", "disabled", "provider_changed", "query_timeout", "query_failed"] {
            let data = try await load(.object(["status": .string(status)]))
            XCTAssertNotEqual(UserCenterText.statusText(data), "刷新完成", status)
            XCTAssertEqual(UserCenterText.detailLines(data), [UserCenterText.statusText(data)], status)
        }
    }

    func testMalformedOrUnboundedResponsesAreRejected() async {
        var bad: [JSONValue] = ["NaN", "1E999999", "123456789012345678901234567890", "not-a-number", "12abc", ""]
            .map { ready([.object(["remaining": .string($0)])]) }
        bad.append(ready([.object(["remaining": .int(5)])]))
        bad.append(ready([]).merging(["queriedAtUtc": .string("invalid")]))
        bad.append(.object(["status": .string("unknown")]))
        bad.append(ready(Array(repeating: .object([:]), count: 65)))
        bad.append(ready([.object(["unit": .string(String(repeating: "u", count: 41))])]))
        for value in bad {
            do { _ = try await load(value); XCTFail("Accepted \(value)") }
            catch { XCTAssertEqual(AccountViewController.errorText(error), "无法读取额度，请检查远程连接后重试。") }
        }
    }

    /// `BigDecimal.stripTrailingZeros().toPlainString()` and the Windows `decimal` bounds.
    func testAmountsAreExactPlainDecimals() {
        let cases: [(String, String?)] = [("12.50", "12.5"), ("100", "100"), ("1E+2", "100"), ("0.000", "0"), ("-0", "0"),
                                          ("+.5", "0.5"), ("5.", "5"), ("1.5e-3", "0.0015"), ("007", "7"),
                                          ("1E28", "1" + String(repeating: "0", count: 28)), ("1E29", nil), ("1E-29", nil), ("12345678901234567890123456789", "12345678901234567890123456789"),
                                          ("1E0000000005", "100000"), (".", nil), ("1e", nil), ("1e+", nil), ("--1", nil), ("1.2.3", nil), ("１", nil), ("1\u{0301}", nil)]
        for (input, expected) in cases { XCTAssertEqual(ProviderUsage.plainDecimal(input), expected, input) }
    }

    private func ready(_ items: [JSONValue]) -> JSONValue {
        .object(["status": .string("ready"), "providerName": .string("大肥鱼"), "queriedAtUtc": .string("2026-12-07T12:30:00Z"), "items": .array(items)])
    }

    private func load(_ provider: JSONValue?) async throws -> JSONValue {
        let gateway = AccountGateway(provider: provider)
        let value = try await SettingsRepository(gateway: gateway).account()
        let command = try XCTUnwrap(gateway.command)
        XCTAssertEqual(command.type, "host.account.get")
        XCTAssertEqual(command.payload["includeProviderUsage"], .bool(true))
        XCTAssertEqual(command.timeout, 60)
        return value
    }
}

private extension JSONValue {
    func merging(_ other: [String: JSONValue]) -> JSONValue { .object((objectValue ?? [:]).merging(other) { $1 }) }
}

private final class AccountGateway: RemoteGateway, @unchecked Sendable {
    let provider: JSONValue?
    var command: RemoteCommand?
    init(provider: JSONValue?) { self.provider = provider }
    func events() -> AsyncStream<RemoteEvent> { AsyncStream { $0.finish() } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        self.command = command
        var payload: [String: JSONValue] = ["available": .bool(false), "buckets": .array([])]
        if let provider { payload["providerUsage"] = provider }
        return RemoteEvent(requestId: command.requestID, eventType: "host.account.result", payload: .object(payload))
    }
}
