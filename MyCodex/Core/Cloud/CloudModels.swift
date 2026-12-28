import Foundation

/// Cloud endpoint for this build. Production requires HTTPS; only a development build may use
/// plain HTTP, and only on the loopback address (the Simulator's host Mac).
struct CloudConfiguration: Equatable, Sendable {
    let origin: URL
    let environment: String

    init(origin: String, environment: String) throws {
        guard environment == "production" || environment == "development",
              let components = URLComponents(string: origin.trimmingCharacters(in: .whitespaces)),
              let host = components.host, !host.isEmpty, components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil, components.path.isEmpty || components.path == "/",
              components.scheme == "https" || environment == "development" && components.scheme == "http" && host == "127.0.0.1",
              var url = components.url else { throw CloudError.endpointUnavailable }
        if url.absoluteString.hasSuffix("/") { url = URL(string: String(url.absoluteString.dropLast())) ?? url }
        self.origin = url
        self.environment = environment
    }

    static func bundled(_ bundle: Bundle = .main) throws -> Self {
        let configuration = try Self(origin: bundle.object(forInfoDictionaryKey: "MyCodexCloudOrigin") as? String ?? "",
                                     environment: bundle.object(forInfoDictionaryKey: "MyCodexCloudEnvironment") as? String ?? "")
        #if !DEBUG
        // A developer's local Cloud override must never reach an archive or TestFlight build.
        guard configuration.environment == "production" else { throw CloudError.endpointUnavailable }
        #endif
        return configuration
    }

    /// Relay URLs come from Cloud replies and must still match this build's transport policy.
    func validateSocket(_ value: String) throws -> URL {
        guard let components = URLComponents(string: value), let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              components.path == "/v2/ws",
              components.scheme == "wss" || environment == "development" && components.scheme == "ws" && host == "127.0.0.1",
              let url = components.url else { throw CloudError.endpointUnavailable }
        return url
    }
}

struct CloudError: Error, Equatable, Sendable, LocalizedError {
    let status: Int
    let code: String

    static let wakeHint = "如果希望以后从手机打开，请在电脑的“设备连接”中允许。"
    static let endpointUnavailable = CloudError(status: 0, code: "cloud_endpoint_unavailable")
    static let network = CloudError(status: 0, code: "network")
    static let signInRequired = CloudError(status: 401, code: "sign_in_required")
    static let invalidResponse = CloudError(status: 0, code: "invalid_response")

    var isNetwork: Bool { status == 0 && code == "network" }
    var errorDescription: String? { userMessage }

    var userMessage: String {
        switch code {
        case "host_offline": return "电脑已离线，请在电脑上打开 MyCodex。" + Self.wakeHint
        case "host_starting": return "电脑没有在一分钟内打开这个目标。请稍后重试，或在电脑上查看 MyCodex 是否有窗口等待处理。"
        case "target_key_changed": return "电脑身份已变化。请在电脑上核对当前执行目标。"
        case "device_identity_reset": return "本机安全密钥已重置，请重新登录。"
        // Phone registration:
        // case "account_exists": return "该联系方式已注册，请登录。"
        case "last_contact": return "至少保留一种已绑定的联系方式。"
        case "incorrect_password": return "当前密码不正确。"
        case "invalid_contact": return "请输入有效的邮箱或中国大陆手机号。"
        case "invalid_code": return "验证码错误或已过期，请重新获取。"
        case "contact_in_use", "contact_already_bound": return "该联系方式已被绑定，或当前账号已绑定同类联系方式。"
        case "sms_unavailable": return "短信服务暂不可用，请稍后重试。"
        case "invalid_password": return "请输入至少八个字符的密码。"
        case "membership_required": return "配对或远程连接电脑需要有效的云端会员。"
        case "network": return "无法访问 MyCodex 云服务，请检查网络后重试。"
        case "cloud_endpoint_unavailable": return "云服务地址无效，请更新 MyCodex 手机版。"
        case "invalid_response": return "云服务返回了无法识别的数据，请稍后重试。"
        default: break
        }
        if status == 401 { return "登录信息无效，请检查邮箱或手机号、密码及验证码后重试。" }
        if code == "recent_login_required" { return "请重新登录，在五分钟内再次确认注销账号。" }
        if status == 403 { return "当前操作未获授权。请在“我的电脑”查看配对状态，并确认电脑已开放这个目标。" }
        if status == 429 { return "请求过于频繁，请稍后再试。" }
        if code == "host_upgrade_required" { return "请先更新该电脑上的 MyCodex，再打开新版重试。" }
        if status == 426 { return "请先更新 MyCodex 手机版。" }
        return "云服务请求失败（\(status)），请稍后重试。"
    }

    /// Selection and reconnection may retry these; authorization and version failures need the user.
    var isTransient: Bool {
        status == 0 && code == "network" || status == 429 || status >= 500 ||
            status == 409 && (code == "host_offline" || code == "host_starting")
    }
}

struct CloudTarget: Equatable, Sendable, Identifiable {
    let id: String
    let computerId: String
    let computer: String
    let name: String
    let grant: String
    let signingKey: String
    let agreementKey: String
    var protocolVersion: Int = 2
    var bindingVersion: Int64 = 0
    var sameNameOnComputer = false

    var displayName: String { sameNameOnComputer ? "\(name)（\(id.prefix(8))）" : name }
    var label: String { "\(computer)（\(computerId.prefix(8))） / \(displayName)" }
    var approved: Bool { grant == "approved" }
}

extension Array where Element == CloudTarget {
    func distinguishingNames() -> [CloudTarget] {
        var counts: [String: Int] = [:]
        for target in self { counts[target.computerId + "\n" + target.name, default: 0] += 1 }
        return map { target in
            var copy = target
            copy.sameNameOnComputer = (counts[target.computerId + "\n" + target.name] ?? 0) > 1
            return copy
        }
    }
    func approved(for computerId: String) -> [CloudTarget] { filter { $0.computerId == computerId && $0.approved } }
    /// The only target, or the target used last on this computer.
    func preferred(lastTarget: String?) -> CloudTarget? { count == 1 ? first : first { $0.id == lastTarget } }
}

struct CloudPeer: Equatable, Sendable, Identifiable {
    let id: String
    let name: String
    let state: String
    let request: String
    let signingKey: String
    let agreementKey: String
    let online: Bool
    let hasLegacyAccess: Bool

    var label: String { "\(name)（\(id.prefix(8))）" }
    var limitedAccess: Bool { state == "legacy" || hasLegacyAccess }
    var canRevoke: Bool { !request.isEmpty && ["approved", "incoming", "outgoing", "legacy"].contains(state) }
    var revokeAction: String {
        if state == "incoming" && limitedAccess { return "拒绝邀请并撤销原有目标权限" }
        if state == "outgoing" && limitedAccess { return "取消邀请并撤销原有目标权限" }
        switch state {
        case "incoming": return "拒绝邀请"
        case "outgoing": return "取消邀请"
        case "legacy": return "撤销原有目标权限"
        default: return "解除配对"
        }
    }
}

struct InvitationReview: Equatable, Sendable {
    let dismissed: [String]
    let active: CloudPeer?
}

extension Array where Element == CloudPeer {
    /// Keeps dismissals only for invitations that are still pending, and prefers the invitation on screen.
    func reviewInvitations(dismissed: [String], currentRequest: String?) -> InvitationReview {
        var incoming: [String: CloudPeer] = [:]
        var order: [String] = []
        for peer in self where peer.state == "incoming" && !peer.request.isEmpty {
            if incoming[peer.request] == nil { order.append(peer.request) }
            incoming[peer.request] = peer
        }
        let retained = dismissed.filter { incoming[$0] != nil }
        let available = order.filter { !retained.contains($0) }
        let active = currentRequest.flatMap { available.contains($0) ? incoming[$0] : nil } ?? available.first.flatMap { incoming[$0] }
        return InvitationReview(dismissed: retained, active: active)
    }
}

struct CloudNotice: Equatable, Sendable, Codable {
    let eventId: String
    let targetId: String
    let sessionId: String
    let mode: String
    let kind: String
    var occurredAt: String?

    var historyKey: String { targetId + "/" + eventId }
    var label: String { kind == "approval" ? "等待审批" : "任务已完成" }
}

struct CloudMembership: Equatable, Sendable {
    let tier: String
    let active: Bool
    let expiresAt: String?
    let trialEligible: Bool
    let enforcementEnabled: Bool

    var restrictionText: String {
        expiresAt == nil ? "当前账号未开通云端会员，无法配对或远程连接电脑。" : "云端会员已到期，无法配对或远程连接电脑。"
    }

    var summaryText: String { summary(in: .current) }

    /// The status line, with the expiry in the given time zone.
    func summary(in timeZone: TimeZone) -> String {
        let formatted = expiresAt.flatMap { Self.formatLocalTime($0, timeZone: timeZone) }
        if active, let formatted { return "云端会员有效，到期时间：\(formatted)" }
        if active { return "云端会员有效" }
        if let formatted { return "云端会员已于 \(formatted) 到期" }
        return "当前账号未开通云端会员"
    }

    private static func formatLocalTime(_ iso: String, timeZone: TimeZone) -> String? {
        guard !iso.isEmpty else { return nil }
        let parser = ISO8601DateFormatter()
        parser.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let date = parser.date(from: iso) ?? ISO8601DateFormatter().date(from: iso)
        guard let date else { return iso }
        let formatter = DateFormatter()
        // A fixed format needs the POSIX locale, or the user's 12/24-hour setting can change it.
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm"
        formatter.timeZone = timeZone
        return formatter.string(from: date)
    }
}

struct CloudAccountInfo: Equatable, Sendable {
    let email: String
    let phone: String
    let hasPassword: Bool
    var membership: CloudMembership? = nil
}

struct CloudIdentity: Equatable, Sendable {
    let accountId: String
    let deviceId: String
    let identifier: String
    var deviceLabel: String { String(deviceId.prefix(8)) }
}

/// A verification code that was actually sent. The resend countdown and ten-minute validity
/// use monotonic uptime so changing the wall clock cannot unlock an early resend.
struct SentCode: Equatable, Sendable {
    let identifier: String
    let challenge: String
    let sentAt: TimeInterval
    var account: String?

    func resendSeconds(now: TimeInterval) -> Int { max(0, Int((60 - max(0, now - sentAt)).rounded(.up))) }
    func matches(_ address: String, owner: String?, now: TimeInterval) -> Bool {
        account == owner && identifier.caseInsensitiveCompare(address.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame
            && now - sentAt >= 0 && now - sentAt < 600
    }
}

struct RelayTicket: Sendable, Equatable {
    let url: URL
    let token: String
}

/// Masks the account identifier for a profile row without hiding which account is signed in.
func maskIdentifier(_ value: String?) -> String {
    guard let value, !value.trimmingCharacters(in: .whitespaces).isEmpty else { return "账号与安全" }
    if let at = value.firstIndex(of: "@") { return String(value.prefix(1)) + "***" + value[at...] }
    if value.count >= 7 { return String(value.prefix(3)) + "****" + String(value.suffix(4)) }
    return "已登录账号"
}
