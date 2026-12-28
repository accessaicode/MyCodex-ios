import Foundation

/// Android `ModelProvider` (`account/ModelProviders.kt`): a provider saved in the computer's
/// authentication center. API keys and service addresses are never sent to the phone.
struct ModelProvider: Equatable, Sendable, Identifiable {
    let id: String
    let version: String
    let name: String
    let kind: String?
    let model: String?
    let accountLabel: String?
    let current: Bool
    let changed: Bool
    let unavailableReason: String?

    /// The current provider can be enabled again only to apply changes saved on the computer.
    var canSwitch: Bool { unavailableReason == nil && (!current || changed) }
}

struct ModelProvidersSnapshot: Equatable, Sendable {
    let reconnectRequired: Bool
    let providers: [ModelProvider]
    var current: ModelProvider? { providers.first { $0.current } }
}

enum ProviderSwitchReply: Equatable, Sendable {
    case applied(reconnected: Bool)
    /// The computer refused: nothing changed.
    case refused(String)
    /// The reply was lost; only the provider list can tell what happened.
    case unknown
}

struct ModelProvidersFailure: Error, Equatable { let code: String }

struct ModelProvidersRepository: Sendable {
    static let capability = "authentication.providers.v1"
    let gateway: any RemoteGateway
    var pause: @Sendable () async throws -> Void = { try await Task.sleep(for: .seconds(1)) }

    func load() async -> Result<ModelProvidersSnapshot, ModelProvidersFailure> {
        var result = await loadOnce()
        // The computer answers one list request at a time and may still be busy with one this phone stopped waiting for.
        for _ in 0..<45 where result == .failure(ModelProvidersFailure(code: "account_busy")) {
            do { try await pause() } catch { return result }
            result = await loadOnce()
        }
        return result
    }

    private func loadOnce() async -> Result<ModelProvidersSnapshot, ModelProvidersFailure> {
        do {
            let event = try await gateway.request(RemoteCommand(type: "host.providers.list", timeout: 60))
            if let code = event.errorCode { throw TransportError.remote(code) }
            guard event.eventType == "host.providers.list.result" else { throw TransportError.invalidResponse }
            return .success(try Self.parse(event.payload))
        } catch { return .failure(ModelProvidersFailure(code: Self.code(error))) }
    }

    func switchTo(_ provider: ModelProvider) async -> ProviderSwitchReply {
        // Every tap is a new operation: replaying the answer to an earlier tap could claim a switch that was undone since.
        let command = RemoteCommand(type: "host.provider.apply",
                                    payload: .object(["providerId": .string(provider.id), "expectedVersion": .string(provider.version)]),
                                    operationID: OperationID.make(), timeout: 120)
        do {
            let event = try await gateway.request(command)
            if let code = event.errorCode { throw TransportError.remote(code) }
            guard event.eventType == "host.provider.apply.result" else { return .unknown }
            return .applied(reconnected: event.payload["reconnected"].boolValue ?? false)
        } catch TransportError.remote(let code) {
            return ["request_timeout", "operation_outcome_unknown"].contains(code) ? .unknown : .refused(code)
        } catch { return .unknown }
    }

    static func parse(_ payload: JSONValue) throws -> ModelProvidersSnapshot {
        guard let reconnect = payload["reconnectRequired"].boolValue, let rows = payload["providers"].arrayValue else {
            throw TransportError.invalidResponse
        }
        return ModelProvidersSnapshot(reconnectRequired: reconnect, providers: try rows.map { row in
            func text(_ key: String) throws -> String? {
                if row[key] == .null { return nil }
                guard let value = row[key].stringValue else { throw TransportError.invalidResponse }
                return value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : value
            }
            guard let id = row["id"].stringValue, let version = row["version"].stringValue,
                  let current = row["current"].boolValue, let changed = row["changed"].boolValue else { throw TransportError.invalidResponse }
            return ModelProvider(id: id, version: version, name: try text("name") ?? "未命名提供商", kind: try text("kind"),
                                 model: try text("model"), accountLabel: try text("accountLabel"), current: current, changed: changed,
                                 unavailableReason: try text("unavailableReason"))
        })
    }

    private static func code(_ error: any Error) -> String {
        switch error {
        case TransportError.remote(let code): code
        case TransportError.timeout: "request_timeout"
        case TransportError.disconnected, TransportError.cancelled: "connection_unavailable"
        case TransportError.network, TransportError.closed(_): "connection_failed"
        default: "providers_not_loaded"
        }
    }
}

extension Notification.Name {
    static let modelProvidersChanged = Notification.Name("MyCodex.modelProvidersChanged")
}

/// Outlives the page: the computer finishes a switch whether or not the page is still there, so
/// leaving it must not lose the switch or show the provider from before it.
@MainActor
final class ModelProvidersModel {
    private let repository: ModelProvidersRepository
    private(set) var loading = false
    private(set) var snapshot: ModelProvidersSnapshot?
    private(set) var errorCode: String?
    private(set) var switchingTo: ModelProvider?
    private(set) var switchStatus: String?
    private var refreshAgain = false
    /// A switch whose outcome no list has shown yet. The computer may still be working on it.
    private(set) var unconfirmed: ModelProvider?

    init(repository: ModelProvidersRepository, unconfirmed: ModelProvider? = nil) {
        self.repository = repository; self.unconfirmed = unconfirmed
    }

    /// One request at a time, as on the computer; a refresh asked for meanwhile reads the list once more afterwards.
    func refresh() {
        // The switch reads the list itself once the computer has answered.
        guard switchingTo == nil else { return }
        refreshAgain = true
        guard !loading else { return }
        loading = true
        changed()
        Task {
            while refreshAgain {
                refreshAgain = false
                show(await repository.load())
            }
            // The outcome of an earlier switch must not hide what the computer reports now, but a
            // switch that lost its connection is checked against the first list read afterwards.
            switchStatus = nil
            if errorCode == nil, let target = unconfirmed {
                switchStatus = ModelProvidersText.outcome(target, .unknown, after: snapshot)
                unconfirmed = nil
            }
            loading = false
            changed()
        }
    }

    func switchTo(_ provider: ModelProvider) {
        guard !loading, switchingTo == nil else { return }
        switchingTo = provider
        unconfirmed = provider
        switchStatus = nil
        changed()
        Task {
            let reply = await repository.switchTo(provider)
            let after = await repository.load()
            show(after)
            if reply != .unknown || errorCode == nil { unconfirmed = nil }
            switchStatus = ModelProvidersText.outcome(provider, reply, after: try? after.get())
            switchingTo = nil
            changed()
        }
    }

    /// Says why a confirmed switch was not started, or clears an earlier outcome.
    func report(_ status: String?) { switchStatus = status; changed() }

    private func show(_ result: Result<ModelProvidersSnapshot, ModelProvidersFailure>) {
        // A failed refresh keeps the last list readable, but it is marked as outdated and cannot be switched from.
        switch result {
        case .success(let value): snapshot = value; errorCode = nil
        case .failure(let failure): errorCode = failure.code
        }
    }

    private func changed() { NotificationCenter.default.post(name: .modelProvidersChanged, object: self) }
}

/// The model of the current connection. A replaced connection cancels what the old one was
/// waiting for, so its state starts over, except for a switch still to be confirmed.
@MainActor
final class ModelProvidersStore {
    private var current: (binding: BindingID, generation: UInt64, model: ModelProvidersModel)?

    func model(for context: RemoteContext) -> ModelProvidersModel {
        if let current, current.binding == context.binding.id, current.generation == context.generation { return current.model }
        let unconfirmed = current?.binding == context.binding.id ? current?.model.unconfirmed : nil
        let model = ModelProvidersModel(repository: ModelProvidersRepository(gateway: context.gateway), unconfirmed: unconfirmed)
        current = (context.binding.id, context.generation, model)
        return model
    }
}

/// Texts shared with Android `ModelProviders.kt`. The current provider has the system checkmark
/// and selected state instead of the word "当前".
enum ModelProvidersText {
    /// Aggregation is always mentioned: it can be turned on at the computer while this question is open.
    static let confirmation = "这会修改当前目标的全局 Codex 配置，使用同一配置的其他 Codex 程序也会受影响。现有会话可能需要更换模型或新建会话。"
        + "如果电脑已开启聚合，它还会成为默认提供商。"
    static let listChanged = "没有切换：电脑上的配置已变化，请核对列表后重新选择。"

    static func switching(_ provider: ModelProvider) -> String { "正在切换到「\(provider.name)」，电脑会重新连接 Codex，可能需要一两分钟。" }

    static func detail(_ provider: ModelProvider, outdated: Bool = false) -> String {
        let state: String? = if provider.current && outdated { "上次读取时为当前" }
            else if let reason = provider.unavailableReason { unavailable(reason) }
            else if provider.current && provider.changed { "有已保存的更改尚未启用" }
            else { nil }
        let kind: String? = switch provider.kind {
        case "chatgpt": "ChatGPT 账号"
        case "official_api": "OpenAI 官方 API"
        case "responses", "chat_completions", "anthropic": "第三方 API"
        default: nil
        }
        return [state, kind, provider.model, provider.accountLabel].compactMap { $0 }.joined(separator: "，")
    }

    private static func unavailable(_ reason: String) -> String {
        switch reason {
        case "reauthentication_required": "需要在电脑上重新登录"
        case "account_missing": "尚未关联账号，请在电脑上设置"
        case "api_key_missing": "缺少 API Key，请在电脑上填写"
        default: "手机无法启用，请在电脑上处理"
        }
    }

    static func status(_ snapshot: ModelProvidersSnapshot?, errorCode: String?) -> String {
        if let errorCode { return error(errorCode) }
        guard let snapshot, !snapshot.providers.isEmpty else { return "电脑上还没有保存提供商，请先在电脑的认证中心添加。" }
        if snapshot.reconnectRequired { return "电脑上的 Codex 尚未重新连接。请在电脑的认证中心选择“重试连接”，然后再切换。" }
        return snapshot.current.map { "当前提供商：\($0.name)" } ?? "暂时无法确认电脑正在使用哪个提供商，它可能还没有保存到认证中心。"
    }

    static func outcome(_ target: ModelProvider, _ reply: ProviderSwitchReply, after: ModelProvidersSnapshot?) -> String {
        result(target, reply, after: after) + (after == nil ? "列表没有刷新成功，下面的内容可能已过期，请点“刷新”。" : "")
    }

    private static func result(_ target: ModelProvider, _ reply: ProviderSwitchReply, after: ModelProvidersSnapshot?) -> String {
        if case .refused(let code) = reply {
            // The computer itself could not tell whether the switch happened, so this must not say it did not.
            if code == "operation_unknown" { return error(code) }
            // The list is newer than the refusal, and nothing can be switched before the computer has reconnected.
            if after?.reconnectRequired == true { return "没有切换：" + error("reconnect_required") }
            if after != nil, code == "reconnect_required" { return "没有切换：电脑刚才还没有重新连接 Codex，现在已恢复，请重新选择。" }
            return "没有切换：" + error(code)
        }
        let current = after?.current
        let confirmed = current.map { $0.id == target.id && !$0.changed }
        let name = current.flatMap { $0.id == target.id ? $0.name : nil } ?? target.name
        let applied = reply != .unknown
        // The list is newer than the reply: someone may have reconnected the computer in between.
        let disconnected = after?.reconnectRequired ?? (reply == .applied(reconnected: false))
        if applied && confirmed != false || confirmed == true {
            return disconnected ? "已切换到「\(name)」，但电脑上的 Codex 没有重新连接。请在电脑的认证中心选择“重试连接”。" : "已切换到「\(name)」。"
        }
        if let current { return "没有确认切换成功，当前提供商仍是「\(current.name)」。电脑可能还在处理，请稍后刷新核对。" }
        return "没有确认切换结果。"
    }

    static func error(_ code: String) -> String {
        switch code {
        case "runtime_busy", "route_requests_active", "route_busy": "电脑正在运行任务、使用语音聊天或更改配置，请等这些结束后再试。没有停止任何任务。"
        case "settings_window_open": "电脑上正打开着认证中心或选项窗口，请关闭后再试。"
        case "reconnect_required": "电脑上的 Codex 尚未重新连接，请先在电脑的认证中心选择“重试连接”。"
        case "operation_unknown": "电脑无法确认切换结果，请在电脑的认证中心核对并选择“重试连接”。"
        case "version_conflict", "config_conflict", "provider_not_found": "电脑上的配置已变化，请刷新后重试。"
        case "reauthentication_required", "reauth_required": "这个账号需要先在电脑上重新登录。"
        case "account_missing", "account_not_found", "account_unavailable": "这个配置的账号不可用，请在电脑上检查。"
        case "api_key_missing": "这个配置缺少 API Key，请在电脑上填写。"
        case "account_busy": "电脑仍在处理上一个请求，请稍后再试。"
        case "pairing_revoked": "这台手机的配对已在电脑上取消。"
        case "provider_read_timeout", "backend_unavailable": "电脑的认证后台没有及时响应，请稍后重试。"
        case "providers_not_loaded": "无法识别电脑返回的内容，请更新 MyCodex 后重试。"
        case "connection_unavailable", "connection_failed", "request_timeout", "duplicate_request", "unsupported_command", "operation_failed",
             "response_too_large": RemoteErrorText.text(code)
        default: "电脑的认证中心报告了问题（\(TransportError.safeCode(code))），请在电脑上查看。"
        }
    }
}
