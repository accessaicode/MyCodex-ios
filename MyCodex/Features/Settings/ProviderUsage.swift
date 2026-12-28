import Foundation

/// Android `ProviderUsageSnapshot` (`account/ProviderUsage.kt`): the third-party provider quota that
/// Windows reads for an API configuration and returns as `providerUsage` of `host.account.result`.
struct ProviderUsage: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let planName: String?
        /// Exact host amounts, already normalised like `BigDecimal.stripTrailingZeros().toPlainString()`.
        let remaining: String?, used: String?, total: String?
        let unit: String?
        let isValid: Bool?
    }
    let status: String
    let providerName: String?
    let queriedAt: Date?
    let items: [Item]

    static let statuses: Set<String> = ["ready", "backend_unsupported", "no_provider", "not_configured", "disabled",
                                        "provider_changed", "query_timeout", "query_failed"]
    /// Android `UserCenterSnapshot.statusText()` when Windows does not send `providerUsage`.
    static let hostTooOld = "Windows 端尚未支持三方额度，请先更新 Windows 版 MyCodex。"

    var statusText: String {
        switch status {
        case "ready": UserCenterText.refreshed
        case "backend_unsupported": "电脑认证后端不支持额度查询，请在电脑认证中心更新。"
        case "no_provider": "当前配置不是已保存的三方提供商，请检查电脑认证中心。"
        case "not_configured": "此提供商尚未配置额度查询，请在电脑认证中心设置。"
        case "disabled": "此提供商未启用额度查询，请在电脑认证中心开启。"
        case "provider_changed": "查询期间电脑提供商已变化，请刷新重试。"
        case "query_timeout": "额度查询超时，请稍后刷新重试。"
        default: "额度查询失败，请检查电脑上的额度查询配置后重试。"
        }
    }

    func detailLines(timeZone: TimeZone = .current) -> [String] {
        var lines: [String] = []
        if let name = providerName, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append("提供商：" + name) }
        guard status == "ready" else { return lines + [statusText] }
        if items.isEmpty { lines.append("提供商未返回额度信息。") }
        for item in items {
            if let plan = item.planName, !plan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { lines.append("方案：" + plan) }
            if item.isValid == false { lines.append("额度状态：不可用"); continue }
            let unit = item.unit.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : " " + $0 } ?? ""
            for (label, value) in [("剩余额度", item.remaining), ("已用额度", item.used), ("总额度", item.total)] {
                if let value { lines.append("\(label)：\(value)\(unit)") }
            }
            if item.remaining == nil, item.used == nil, item.total == nil { lines.append("未提供额度数值。") }
        }
        if let queriedAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = timeZone; formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
            lines.append("更新时间：" + formatter.string(from: queriedAt))
        }
        return lines
    }

    /// Android `toProviderUsage()`: nil when Windows sent none (an older host); anything malformed,
    /// unknown or unbounded throws so the page reports the account as unreadable.
    static func parse(_ value: JSONValue) throws -> ProviderUsage? {
        if value == .null { return nil }
        guard value.objectValue != nil, let status = value["status"].stringValue, statuses.contains(status) else { throw TransportError.invalidResponse }
        var items: [Item] = [], queriedAt: Date?
        if status == "ready" {
            guard let array = value["items"].arrayValue, array.count <= 64,
                  let time = value["queriedAtUtc"].stringValue, let date = UserCenterText.parseInstant(time) else { throw TransportError.invalidResponse }
            queriedAt = date
            items = try array.map { item in
                guard item.objectValue != nil else { throw TransportError.invalidResponse }
                let valid: Bool?
                switch item["isValid"] { case .null: valid = nil; case .bool(let v): valid = v; default: throw TransportError.invalidResponse }
                return Item(planName: try text(item["planName"], limit: 200), remaining: try amount(item["remaining"]),
                            used: try amount(item["used"]), total: try amount(item["total"]),
                            unit: try text(item["unit"], limit: 40), isValid: valid)
            }
        }
        return ProviderUsage(status: status, providerName: try text(value["providerName"], limit: 200), queriedAt: queriedAt, items: items)
    }

    private static func text(_ value: JSONValue, limit: Int) throws -> String? {
        if value == .null { return nil }
        guard let text = value.stringValue, text.utf16.count <= limit else { throw TransportError.invalidResponse }
        return text
    }

    /// A decimal string Windows' `decimal` can hold (Android: precision ≤ 29, scale −28…28), shown
    /// exactly without trailing zeros. `Decimal(string:)` accepts trailing junk, so this parses by hand.
    static func amount(_ value: JSONValue) throws -> String? {
        guard let text = try text(value, limit: 64) else { return nil }
        guard let plain = plainDecimal(text) else { throw TransportError.invalidResponse }
        return plain
    }

    static func plainDecimal(_ text: String) -> String? {
        var rest = Substring(text), negative = false
        if let sign = rest.first, sign == "+" || sign == "-" { negative = sign == "-"; rest = rest.dropFirst() }
        var exponent = 0
        if let e = rest.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            var digits = rest[rest.index(after: e)...], expNegative = false
            if let sign = digits.first, sign == "+" || sign == "-" { expNegative = sign == "-"; digits = digits.dropFirst() }
            guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigitCharacter) else { return nil }
            digits = digits.drop { $0 == "0" }
            if digits.isEmpty { digits = "0" }
            guard digits.count <= 9, digits.allSatisfy(\.isASCIIDigitCharacter), let parsed = Int(digits) else { return nil }
            exponent = expNegative ? -parsed : parsed
            rest = rest[..<e]
        }
        let parts = rest.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        let whole = parts[0], fraction = parts.count > 1 ? parts[1] : ""
        guard !(whole.isEmpty && fraction.isEmpty), (whole + fraction).allSatisfy(\.isASCIIDigitCharacter) else { return nil }
        var digits = String((whole + fraction).drop { $0 == "0" })
        let precision = max(digits.count, 1), scale = fraction.count - exponent
        guard precision <= 29, (-28...28).contains(scale) else { return nil }
        if digits.isEmpty { return "0" }
        // stripTrailingZeros, then toPlainString.
        var shift = scale
        while digits.hasSuffix("0") { digits.removeLast(); shift -= 1 }
        let body: String
        if shift <= 0 { body = digits + String(repeating: "0", count: -shift) }
        else if shift >= digits.count { body = "0." + String(repeating: "0", count: shift - digits.count) + digits }
        else { body = digits.prefix(digits.count - shift) + "." + digits.suffix(shift) }
        return (negative ? "-" : "") + body
    }
}

private extension Character {
    var isASCIIDigitCharacter: Bool { isASCII && isNumber }
}
