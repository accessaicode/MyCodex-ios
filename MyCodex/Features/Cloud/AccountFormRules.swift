import Foundation

/// Copy and enable rules of Android `CloudAccountPage`, kept free of UIKit so they can be tested.
extension AccountPurpose {
    /// Android `accountFormTitle(purpose, signedIn)`.
    func title(signedIn: Bool) -> String {
        switch self {
        case .login: return signedIn ? "账号与安全" : "登录 MyCodex 账号"
        // Phone registration:
        // case .register: return "注册账号"
        case .reset: return signedIn ? "修改登录密码" : "找回密码"
        case .contacts: return "管理邮箱和手机号"
        case .bindEmail: return "绑定邮箱"
        case .bindPhone: return "绑定手机号"
        case .unbindEmail: return "解绑邮箱"
        case .unbindPhone: return "解绑手机号"
        }
    }

    var binding: Bool { self == .bindEmail || self == .bindPhone }
    var unbinding: Bool { self == .unbindEmail || self == .unbindPhone }
    var contactEdit: Bool { binding || unbinding }
    /// Purposes whose form asks for a six-digit code (Android: not login and not unbinding).
    var sendsCode: Bool { /* Phone registration: self == .register || */ self == .reset || binding }
    var phoneContact: Bool { self == .bindPhone || self == .unbindPhone }
    var emailContact: Bool { self == .bindEmail || self == .unbindEmail }

    var identifierLabel: String { !contactEdit ? "邮箱或手机号" : emailContact ? "邮箱" : "中国大陆手机号" }
    var passwordLabel: String { self == .login || contactEdit ? "密码" : "设置新密码（至少八个字符）" }
    func actionLabel(signedIn: Bool) -> String { self == .login ? "登录" : title(signedIn: signedIn) }
}

enum AccountForm {
    /// Android shows this for any failure that is not a Cloud reply.
    static let networkMessage = "无法访问账号服务，请检查网络后重试。"
    static let missingInput = "请输入邮箱或手机号和密码。"
    static let codeSent = "验证码已发送，请查收。"
    static let codeFailed = "验证码发送失败。"
    static let passwordUpdated = "密码已更新。"

    /// `nil` for a cancelled operation, which shows nothing.
    static func message(for error: any Error) -> String? {
        if error is CancellationError { return nil }
        if let error = error as? CloudError, !error.isNetwork { return error.userMessage }
        return networkMessage
    }

    static func isBlank(_ value: String) -> Bool { value.allSatisfy(\.isWhitespace) }

    /// Digits only, at most six (Android filters `'0'..'9'` and takes six).
    static func filterCode(_ value: String) -> String {
        String(value.filter { $0.isASCII && $0.isWholeNumber }.prefix(6))
    }

    static func codeButtonTitle(remaining: Int, sent: Bool) -> String {
        if remaining > 0 { return "重新获取（\(remaining) 秒）" }
        return sent ? "重新获取验证码" : "获取验证码"
    }

    /// Whether the code may be requested now, apart from the busy state.
    static func canRequestCode(purpose: AccountPurpose, identifier: String, remaining: Int) -> Bool {
        !isBlank(identifier) && remaining == 0 && (!purpose.binding || identifier.contains("@") == purpose.emailContact)
    }

    /// Whether the main action is enabled, apart from the busy state.
    static func canSubmit(purpose: AccountPurpose, identifier: String, password: String, hasSentCode: Bool, code: String) -> Bool {
        purpose == .login || purpose.unbinding && !password.isEmpty
            || !isBlank(identifier) && !password.isEmpty && hasSentCode && code.count == 6
    }

    /// Android `email.ifBlank { phone }` when changing the password of a signed-in account.
    static func passwordIdentifier(_ info: CloudAccountInfo) -> String { isBlank(info.email) ? info.phone : info.email }
}
