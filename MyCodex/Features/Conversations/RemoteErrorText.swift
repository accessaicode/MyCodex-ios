import Foundation

/// Mirrors Android `remoteErrorText` (CodingModels.kt): host and connection error codes become
/// Chinese text everywhere; unknown codes are shown as the sanitized code.
enum RemoteErrorText {
    /// Codes after which the host may already have executed the write.
    static let uncertainSendCodes: Set<String> = ["request_timeout", "operation_outcome_unknown"]
    static let uncertainSendText = "发送结果待确认，请查看此设备的最新历史后再决定是否发送。"

    // Use the host's reason code only. A provider's original error can include credentials.
    static func turnText(_ kind: String) -> String? {
        switch kind {
        case "quota": "模型额度已用完，请等待额度恢复或切换账号。"
        case "rate_limit": "请求过于频繁，请稍后重试。"
        case "context": "会话上下文已达上限，请压缩上下文或新建会话。"
        case "auth": "模型服务认证失败，请检查登录状态或 API Key。"
        case "model": "当前模型不可用，请检查模型名称或切换模型。"
        case "network": "无法连接模型服务，请检查网络后重试。"
        case "busy": "模型服务暂时繁忙，请稍后重试。"
        case "permission": "没有使用该模型的权限，请检查账号权限。"
        case "retrying": "请求暂未成功，正在自动重试。"
        case "failed": "本轮请求失败，请在电脑端查看详情。"
        case "interrupted": "当前响应已中断。"
        case "compacted": "会话上下文已压缩。"
        default: nil
        }
    }

    /// Android `remoteErrorText`: Chinese text for a host or connection error code. Codes this
    /// version does not know are shown as sent so they can still be reported.
    static func text(_ code: String?) -> String {
        let value = code?.trimmingCharacters(in: .whitespaces) ?? ""
        if value.hasPrefix("turn_"), let text = turnText(String(value.dropFirst(5))) { return text }
        switch value {
        case "", "unknown", "error": return "未知错误。"
        case "operation_outcome_unknown": return "电脑可能已经执行。请先刷新会话或待审批列表，确认结果。"
        case "operation_conflict": return "电脑记录的操作内容不同。请刷新会话并核对当前状态。"
        case "operation_expired": return "这项操作的确认记录已过期。请先到电脑或会话中核对结果。"
        case "operation_id_required": return "请更新手机端 MyCodex，再尝试操作。"
        case "send_result_unknown": return uncertainSendText
        case "unavailable", "no_device", "connection_unavailable": return "目标尚未连接，请连接后重试。"
        case "connection_failed", "connection_closed", "connection_timeout", "connection_setup_failed",
             "network_error", "send_failed", "secure_send_failed": return "与电脑的连接中断，请检查网络后重试。"
        case "request_timeout": return "电脑没有及时响应，请稍后重试。"
        case "unsupported_command": return "Windows 端不支持此操作，请先更新 Windows 版 MyCodex。"
        case "operation_not_available": return "Windows 端当前无法执行此操作。"
        case "mobile_upgrade_required": return "请更新手机端 MyCodex 后重试。"
        case "invalid_command", "invalid_input": return "请求内容无效，请检查后重试。"
        case "session_busy": return "会话正在处理其他请求，请稍后重试。"
        case "write_lock_denied": return "另一台设备正在操作这台电脑，请稍后重试。"
        case "workspace_not_found": return "找不到这个项目，可能已在电脑上移除。请刷新列表。"
        case "session_not_found": return "找不到这个会话，可能已在电脑上删除。请刷新列表。"
        case "turn_not_found": return "找不到这一轮对话，请刷新会话后重试。"
        case "request_not_found": return "这项请求已处理或已失效。"
        case "message_not_found": return "找不到这条消息，可能已在电脑上删除。请刷新会话。"
        case "message_content_changed": return "消息内容已更新，请重新加载。"
        case "history_changed", "invalid_cursor": return "会话记录已变化，请刷新会话。"
        case "response_too_large": return "内容太多，手机无法一次加载。"
        case "operation_failed": return "电脑执行失败，请稍后重试。"
        case "send_not_accepted": return "电脑没有接受这条消息。"
        case "stop_not_accepted": return "电脑没有停止生成。"
        case "duplicate_request": return "同一请求仍在处理，请稍后重试。"
        case "approval_not_completed", "tool_input_not_completed", "plan_execution_not_completed",
             "operation_not_completed", "settings_not_updated", "session_not_created":
            return "电脑没有完成此操作，请刷新后核对。"
        case "messages_not_loaded", "content_not_loaded", "workspaces_not_loaded", "sessions_not_loaded",
             "settings_not_loaded", "attachments_not_loaded", "account_not_loaded":
            return "无法识别电脑返回的内容，请更新 MyCodex 后重试。"
        default: return TransportError.safeCode(value)
        }
    }

    /// The text for any failure: host codes and connection failures as on Android, other local
    /// failures with their own description.
    static func text(for error: any Error) -> String {
        switch error {
        case TransportError.remote(let code): text(TransportError.safeCode(code))
        case TransportError.disconnected: text("connection_unavailable")
        case TransportError.timeout: text("request_timeout")
        case TransportError.network, TransportError.closed(_): text("connection_failed")
        default: error.localizedDescription
        }
    }

    static func write(_ code: String) -> String { text(code) }

    /// The host code of a remote refusal, or nil for transport/local failures.
    static func code(_ error: any Error) -> String? {
        if case TransportError.remote(let code) = error { return TransportError.safeCode(code) }
        return nil
    }

    /// Reason text for a failed write or load.
    static func reason(_ error: any Error) -> String { text(for: error) }

    /// "<操作>失败：<原因>", used for send, stop, interaction responses and session creation.
    static func failure(_ operation: String, _ error: any Error) -> String {
        operation + "失败：" + reason(error)
    }

    /// Android load failures ("会话加载失败：<原因>", "插件列表加载失败：<原因>").
    static func load(_ subject: String, _ error: any Error) -> String {
        subject + "加载失败：" + reason(error)
    }

    /// Fork, compact and other thread operations also explain unsupported or busy hosts.
    static func threadOperation(_ operation: String, _ error: any Error) -> String {
        let reason: String
        reason = Self.reason(error)
        return operation + "失败：" + reason
    }
}
