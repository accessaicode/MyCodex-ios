import UIKit

/// Android `UserCenterPage`, titled "模型账号与用量": the account and quota lines of `detailLines()`
/// and "刷新". A status line shows only while the first read runs or when a read failed; that a
/// refresh finished is announced, not kept on the page. After the same target reconnects it reads
/// the account again through the new connection (`ReconnectingPage`).
@MainActor
final class AccountViewController: SettingsListController, ReconnectingPage {
    private var repository: SettingsRepository
    private let initialContext: RemoteContext
    private var loading = false
    private var token: UInt64 = 0
    private var data: JSONValue?
    private var status = "正在刷新..."
    private lazy var availability: ContextAvailability = {
        let availability = ContextAvailability(context: initialContext) { [weak self] _ in self?.repaint() }
        availability.reconnected = { [weak self] next in self?.adopt(next) }
        return availability
    }()
    /// Explicit connection check; by default the environment's current context decides.
    var isCurrent: (@MainActor () -> Bool)? { didSet { availability.isCurrent = isCurrent } }
    init(context: RemoteContext) {
        initialContext = context; repository = SettingsRepository(gateway: context.gateway)
        super.init(title: "模型账号与用量")
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UIKit") }
    override func viewDidLoad() {
        super.viewDidLoad()
        refreshControl = UIRefreshControl(); refreshControl?.addTarget(self, action: #selector(refresh), for: .valueChanged)
        refresh()
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        availability.follow(shell?.environment)
    }
    /// The same target reconnected: read the account again through the new connection.
    private func adopt(_ next: RemoteContext) {
        repository = SettingsRepository(gateway: next.gateway)
        token &+= 1; loading = false
        if isViewLoaded { refresh() }
    }
    @objc private func refresh() {
        guard !loading else { refreshControl?.endRefreshing(); return }
        guard availability.current else {
            // Android reads the target anyway and fails with `account_not_loaded`.
            status = Self.unreadable
            refreshControl?.endRefreshing(); repaint(); return
        }
        token &+= 1
        let token = token, repository = repository
        loading = true; status = "正在刷新..."; repaint()
        operation = Task { [weak self] in
            let result: Result<JSONValue, any Error>
            do { result = .success(try await repository.account()) } catch { result = .failure(error) }
            guard let self, self.token == token else { return }
            switch result {
            case .success(let value): self.data = value; self.status = UserCenterText.statusText(value)
            // Android shows no stale quota under a failed refresh.
            case .failure(let error): self.data = nil; self.status = Self.errorText(error)
            }
            self.loading = false; self.refreshControl?.endRefreshing(); self.repaint()
            UIAccessibility.post(notification: .announcement, argument: self.status)
        }
    }
    /// Android `describeUserCenterError` for a target that cannot be read: offline, timed out or
    /// an answer that is not an account.
    static let unreadable = "无法读取额度，请检查远程连接后重试。"
    /// Android `describeUserCenterError`. The page always belongs to a target (without one the shell
    /// says "请在“我的电脑”中选择电脑和执行目标。" instead of opening it), so a target that is not
    /// connected or does not answer gets `unreadable`, like Android's `account_not_loaded`.
    static func errorText(_ error: any Error) -> String {
        switch RemoteErrorText.code(error) {
        case "no_device": "请在“我的电脑”中选择电脑和执行目标。"
        case "unsupported_command": "Windows 端版本过低，请先更新 Windows 版 MyCodex。"
        default: unreadable
        }
    }
    private func repaint() {
        _ = availability
        let statusText = !availability.current && !loading ? Self.unreadable : status
        // While the account is read again its lines stay, and "刷新" itself says so.
        let refreshing = loading && data != nil
        var sections: [Section] = []
        // Android has no heading above the status line.
        if statusText != UserCenterText.refreshed, !refreshing { sections.append(Section(title: "", rows: [Row(id: "status", title: statusText)])) }
        if let data {
            let lines = UserCenterText.detailLines(data)
            sections.append(Section(title: "", rows: lines.enumerated().map { Row(id: "detail.\($0.offset)", title: $0.element) }))
        }
        sections.append(Section(title: "", rows: [Row(id: "refresh", title: refreshing ? "正在刷新..." : "刷新",
                                                      action: { [weak self] in self?.refresh() }, command: true, enabled: !loading)]))
        render(sections)
    }
}

/// Android `UserCenterSnapshot.detailLines()` and its formatting helpers (`UserCenter.kt`).
enum UserCenterText {
    struct Window: Equatable { let usedPercent: Double; let durationMinutes: Int64?; let resetsAtUtc: String? }
    struct Credits: Equatable { let hasCredits: Bool; let unlimited: Bool; let balance: String? }
    struct Bucket: Equatable { let id: String?; let name: String?; let primary: Window?; let secondary: Window?; let credits: Credits? }

    static func detailLines(_ data: JSONValue, now: Date = Date(), timeZone: TimeZone = .current) -> [String] {
        // An API configuration shows the provider's quota instead of the ChatGPT account (Android).
        guard data["available"].boolValue == true else {
            return (try? ProviderUsage.parse(data["providerUsage"]))??.detailLines(timeZone: timeZone) ?? [statusText(data)]
        }
        var lines = ["邮箱：" + (nonBlank(data["email"].stringValue) ?? "(未提供)"),
                     "方案：" + (nonBlank(data["planType"].stringValue) ?? "(未知)")]
        var hasQuota = false
        for bucket in sortedBuckets(buckets(data["buckets"])) {
            let prefix = isSpark(searchText(bucket)) ? "Spark：" : ""
            if let primary = bucket.primary { lines.append(prefix + windowText(primary, primary: true, now: now, timeZone: timeZone)); hasQuota = true }
            if let secondary = bucket.secondary { lines.append(prefix + windowText(secondary, primary: false, now: now, timeZone: timeZone)); hasQuota = true }
            if bucket.primary == nil, bucket.secondary == nil, let credits = bucket.credits {
                lines.append("积分信息：\(creditsText(credits))。"); hasQuota = true
            }
        }
        if !hasQuota { lines.append("(暂无额度信息)") }
        let available = (data["resetCredits"].arrayValue ?? []).filter {
            $0["status"].stringValue?.lowercased() == "available" && $0["expiresAtUtc"].stringValue != nil
        }
        for (index, credit) in available.enumerated() {
            lines.append("重置次数\(index + 1)：" + resetTime(credit["expiresAtUtc"].stringValue, event: .expiry, now: now, timeZone: timeZone))
        }
        let usage = data["tokenUsage"]
        if usage.objectValue != nil {
            if let lifetime = usage["lifetimeTokens"].intValue { lines.append("累计 token：" + tokenCount(lifetime)) }
            if let peak = usage["peakDailyTokens"].intValue { lines.append("单日峰值 token：" + tokenCount(peak)) }
            let current = usage["currentStreakDays"].intValue, longest = usage["longestStreakDays"].intValue
            if current != nil || longest != nil {
                lines.append("连续使用：当前 \(current.map(String.init) ?? "(未知)") 天，最长 \(longest.map(String.init) ?? "(未知)") 天")
            }
            let days = (usage["dailyBuckets"].arrayValue ?? []).compactMap { day -> (String, Int64)? in
                guard let date = nonBlank(day["startDate"].stringValue), let tokens = day["tokens"].intValue else { return nil }
                return (date, tokens)
            }
            for (date, tokens) in days.sorted(by: { $0.0 > $1.0 }).prefix(7) { lines.append(usageDate(date) + "：" + tokenCount(tokens)) }
        }
        lines.append(data["resetCreditsAvailableCount"].intValue.map { "重置额度（剩余\($0)次）" } ?? "重置额度（不可用）")
        return lines
    }

    static let refreshed = "刷新完成"
    /// Android `UserCenterSnapshot.statusText()`: a failed provider query is not "刷新完成".
    static func statusText(_ data: JSONValue) -> String {
        guard data["available"].boolValue != true else { return refreshed }
        return (try? ProviderUsage.parse(data["providerUsage"]))??.statusText ?? ProviderUsage.hostTooOld
    }

    static func buckets(_ value: JSONValue) -> [Bucket] {
        func window(_ value: JSONValue) -> Window? {
            let used: Double
            switch value["usedPercent"] { case .double(let v): used = v; case .int(let v): used = Double(v); default: return nil }
            guard used.isFinite else { return nil }
            return Window(usedPercent: used, durationMinutes: value["durationMinutes"].intValue, resetsAtUtc: value["resetsAtUtc"].stringValue)
        }
        return (value.arrayValue ?? []).compactMap { bucket in
            guard bucket.objectValue != nil else { return nil }
            let credits = bucket["credits"].objectValue == nil ? nil
                : Credits(hasCredits: bucket["credits"]["hasCredits"].boolValue ?? false, unlimited: bucket["credits"]["unlimited"].boolValue ?? false,
                          balance: bucket["credits"]["balance"].stringValue)
            return Bucket(id: bucket["id"].stringValue, name: bucket["name"].stringValue,
                          primary: window(bucket["primary"]), secondary: window(bucket["secondary"]), credits: credits)
        }
    }

    /// Android `userCenterBucketComparator`: Codex / all-model buckets first, then Spark, fast,
    /// general and the rest; then by label and id.
    static func sortedBuckets(_ buckets: [Bucket]) -> [Bucket] {
        buckets.enumerated().sorted { left, right in
            let a = left.element, b = right.element
            if rank(a) != rank(b) { return rank(a) < rank(b) }
            let labelA = displayLabel(a).lowercased(), labelB = displayLabel(b).lowercased()
            if labelA != labelB { return labelA < labelB }
            let idA = (a.id ?? "").lowercased(), idB = (b.id ?? "").lowercased()
            if idA != idB { return idA < idB }
            return left.offset < right.offset
        }.map(\.element)
    }
    private static func rank(_ bucket: Bucket) -> Int {
        let text = searchText(bucket)
        if isSpark(text) { return 1 }
        if ["codex", "all model", "all-model", "all_model", "全模型"].contains(where: text.contains) { return 0 }
        if ["fast", "quick", "5.3", "快速"].contains(where: text.contains) { return 2 }
        if ["general", "default", "common", "shared", "通用", "gpt-5", "gpt 5"].contains(where: text.contains) { return 3 }
        return 4
    }
    private static func searchText(_ bucket: Bucket) -> String { "\(bucket.name ?? "") \(bucket.id ?? "")".lowercased() }
    private static func isSpark(_ text: String) -> Bool { text.contains("spark") || text.contains("5.3") }
    private static func displayLabel(_ bucket: Bucket) -> String {
        if let name = bucket.name?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty { return name }
        let id = bucket.id?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return String(id.split(separator: ":", omittingEmptySubsequences: false).last ?? "").replacingOccurrences(of: "_", with: " ")
    }

    /// "5小时剩余75%，10月27日20点，2小时30分钟后重置".
    static func windowText(_ window: Window, primary: Bool, now: Date, timeZone: TimeZone) -> String {
        let remaining = min(100, max(0, 100 - window.usedPercent))
        return "\(windowLabel(window.durationMinutes, primary: primary))剩余\(percent(remaining))%，"
            + resetTime(window.resetsAtUtc, event: .reset, now: now, timeZone: timeZone)
    }
    static func windowLabel(_ minutes: Int64?, primary: Bool) -> String {
        guard let minutes, minutes > 0 else { return primary ? "本周期" : "附加周期" }
        switch minutes {
        case 60: return "1小时"
        case 300: return "5小时"
        case 1_440: return "每天"
        case 10_080: return "每周"
        default:
            if minutes % 1_440 == 0 { return "\(minutes / 1_440)天" }
            if minutes % 60 == 0 { return "\(minutes / 60)小时" }
            return "\(minutes)分钟"
        }
    }
    /// Two decimals without trailing zeros ("12.5", "100").
    static func percent(_ value: Double) -> String {
        var text = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), value)
        while text.hasSuffix("0") { text.removeLast() }
        while text.hasSuffix(".") { text.removeLast() }
        return text
    }
    /// What happens at a time on the usage page (Android `ResetTimeEvent`): its word before and
    /// after the time has passed.
    enum TimeEvent {
        case reset, expiry
        var upcoming: String { self == .reset ? "重置" : "过期" }
        var passed: String { self == .reset ? "已到重置时间" : "已过期" }
    }
    /// Android `formatResetTime`: "10月27日20点，2天3小时后重置", "…点30分…", "…，已到重置时间" once
    /// a reset time has passed ("…，已过期" for an expiry), or "未知时间重置".
    static func resetTime(_ value: String?, event: TimeEvent, now: Date, timeZone: TimeZone) -> String {
        guard let value, let instant = parseInstant(value) else { return "未知时间" + event.upcoming }
        var calendar = Calendar(identifier: .gregorian); calendar.timeZone = timeZone
        let parts = calendar.dateComponents([.month, .day, .hour, .minute], from: instant)
        let month = parts.month ?? 0, day = parts.day ?? 0, hour = parts.hour ?? 0, minute = parts.minute ?? 0
        let time = minute == 0 ? "\(month)月\(day)日\(hour)点" : "\(month)月\(day)日\(hour)点\(minute)分"
        let remaining = instant.timeIntervalSince(now)
        guard remaining > 0 else { return time + "，" + event.passed }
        var total = Int((remaining / 60).rounded(.up))
        let days = total / (24 * 60); total %= 24 * 60
        let hours = total / 60, minutes = total % 60
        var countdown = ""
        if days > 0 { countdown += "\(days)天" }
        if hours > 0 { countdown += "\(hours)小时" }
        if minutes > 0 || countdown.isEmpty { countdown += "\(minutes)分钟" }
        return time + "，" + countdown + "后" + event.upcoming
    }
    static func parseInstant(_ value: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: value) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: value)
    }
    /// Android `formatTokenCount`: 万 and 亿 with up to two decimals (half up), else grouped
    /// digits. A count that rounds up to 10000万 reads as 1亿.
    static func tokenCount(_ value: Int64) -> String {
        if value < 10_000 {
            let formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "zh_CN"); formatter.numberStyle = .decimal; formatter.usesGroupingSeparator = true
            return formatter.string(from: NSNumber(value: value)) ?? String(value)
        }
        let tenThousands = scaled(value, 10_000)
        if value < 100_000_000, tenThousands < 10_000 { return NSDecimalNumber(decimal: tenThousands).stringValue + "万" }
        return NSDecimalNumber(decimal: scaled(value, 100_000_000)).stringValue + "亿"
    }
    private static func scaled(_ value: Int64, _ divisor: Int64) -> Decimal {
        var exact = Decimal(value) / Decimal(divisor), rounded = Decimal()
        NSDecimalRound(&rounded, &exact, 2, .plain)
        return rounded
    }
    /// Android `formatUsageDate`: "10月27日" for an ISO date, otherwise the host text.
    static func usageDate(_ value: String) -> String {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              DateComponents(calendar: Calendar(identifier: .gregorian), year: year, month: month, day: day).isValidDate else { return value }
        return "\(month)月\(day)日"
    }
    /// Android `UserCenterCredits.displayText`.
    static func creditsText(_ credits: Credits) -> String {
        if credits.unlimited { return "无限制" }
        if !credits.hasCredits { return "不可用" }
        return nonBlank(credits.balance) ?? "可用"
    }
    private static func nonBlank(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return value
    }
}
