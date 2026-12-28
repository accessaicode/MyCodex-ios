#if DEBUG
import CryptoKit
import Foundation

/// Compiled only into Debug. The production composition never reads fixture arguments.
///
/// Launch arguments (UI tests only):
/// - `--ui-fixture`: one signed-in account with the paired computer "测试电脑" and its target "Windows".
/// - `--ui-fixture-signed-out` (with `--ui-fixture`): the same isolated stores without a saved
///   Cloud session, so the app starts on the sign-in page without touching the Keychain or network.
/// - `--ui-fixture-keep-local` (with `--ui-fixture`): keeps the fixture's local preferences from the
///   previous fixture launch, to check that settings survive a relaunch.
@MainActor
enum UIHarness {
    static func environment(defaults: UserDefaults? = nil, diagnosticsDirectory: URL? = nil,
                            arguments: [String] = ProcessInfo.processInfo.arguments) async throws -> AppEnvironment {
        let suiteName = "com.mycodex.mobile.ui-fixture.v1"
        let signedOut = arguments.contains("--ui-fixture-signed-out")
        let fixtureDefaults: UserDefaults
        if let defaults { fixtureDefaults = defaults }
        else {
            guard let created = UserDefaults(suiteName: suiteName) else { throw PersistenceError.keyOperationFailed }
            if !arguments.contains("--ui-fixture-keep-local") { created.removePersistentDomain(forName: suiteName) }
            fixtureDefaults = created
        }
        let directory = diagnosticsDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("MyCodex-UIFixture-Diagnostics", isDirectory: true)
        if diagnosticsDirectory == nil, FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
        let diagnostics = Diagnostics(directory: directory)
        let secrets = FixtureSecrets()
        let identity = DeviceIdentity(store: secrets)
        let keys = try await identity.loadOrCreate(allowCreation: true)
        let account = "11111111-1111-4111-8111-111111111111", device = "33333333-3333-4333-8333-333333333333"
        let computer = "22222222-2222-4222-8222-222222222222", target = "44444444-4444-4444-8444-444444444444"
        let hostSigning = P256.Signing.PrivateKey().publicKey.x963Representation
        let hostAgreement = P256.KeyAgreement.PrivateKey().publicKey.x963Representation
        let sessions = CloudSessionStore(store: secrets)
        if !signedOut {
            try await sessions.save(CloudSession(accountId: account, deviceId: device, accessToken: "fixture-token", identifier: "fixture@example.test"))
        }
        let configuration = try CloudConfiguration(origin: "https://fixture.invalid", environment: "production")
        let http = FixtureCloudHTTP(account: account, device: device, computer: computer, target: target,
                                    signing: SecureProtocol.encode(hostSigning), agreement: SecureProtocol.encode(hostAgreement))
        UserDefaults(suiteName: suiteName + ".cloud")?.removePersistentDomain(forName: suiteName + ".cloud")
        UserDefaults(suiteName: suiteName + ".writes")?.removePersistentDomain(forName: suiteName + ".writes")
        let cloud = CloudClient(configuration: configuration, identity: identity, sessions: sessions, http: http, pins: secrets,
                                defaultsSuite: suiteName + ".cloud", deviceName: { "Fixture iPhone" }, sleep: { _ in })
        let registry = DeviceRegistry(store: secrets)
        let fixtureTarget = CloudTarget(id: target, computerId: computer, computer: "测试电脑", name: "Windows", grant: "approved",
                                        signingKey: SecureProtocol.encode(hostSigning), agreementKey: SecureProtocol.encode(hostAgreement),
                                        protocolVersion: 2, bindingVersion: 1)
        if !signedOut, let binding = try await cloud.select(fixtureTarget) { try await registry.saveVerified(binding) }
        _ = keys
        return AppEnvironment(cloud: cloud, registry: registry, identity: identity, drafts: DraftStore(files: FixtureDraftFiles()),
                              navigation: NavigationSelectionStore(files: FixtureDraftFiles()),
                              preferences: LocalPreferences(defaults: fixtureDefaults), diagnostics: diagnostics,
                              recents: RecentSessionStore(defaults: fixtureDefaults), pendingWrites: PendingRemoteWrites(suite: suiteName + ".writes"),
                              makeConnection: { FixtureConnection() })
    }
}

/// Answers the Cloud v2 endpoints with one signed-in account, one paired computer and one target.
private final class FixtureCloudHTTP: CloudHTTP, @unchecked Sendable {
    private let account, device, computer, target, signing, agreement: String
    init(account: String, device: String, computer: String, target: String, signing: String, agreement: String) {
        self.account = account; self.device = device; self.computer = computer; self.target = target
        self.signing = signing; self.agreement = agreement
    }
    func send(_ request: URLRequest) async throws -> (Int, Data) {
        let path = request.url?.path ?? "", method = request.httpMethod ?? "GET"
        func json(_ value: JSONValue) throws -> (Int, Data) { (200, try JSONEncoder().encode(value)) }
        let peerKeys = P256.Signing.PrivateKey().publicKey.x963Representation
        switch (method, path) {
        case ("GET", "/v2/account"):
            return try json(.object(["email": .string("fixture@example.test"), "phone": .string(""), "hasPassword": .bool(true)]))
        case ("GET", "/v2/peers"):
            return try json(.object(["peers": .array([.object([
                "device": .object(["id": .string(computer), "name": .string("测试电脑"), "signingKey": .string(SecureProtocol.encode(peerKeys)),
                                   "agreementKey": .string(SecureProtocol.encode(P256.KeyAgreement.PrivateKey().publicKey.x963Representation))]),
                "state": .string("approved"), "requestId": .string("fixture-request"), "online": .bool(true), "hasLegacyAccess": .bool(false)])])]))
        case ("GET", "/v2/targets"):
            return try json(.object(["targets": .array([.object([
                "id": .string(target), "hostDeviceId": .string(computer), "computerName": .string("测试电脑"), "name": .string("Windows"),
                "grant": .string("approved"), "signingKey": .string(signing), "agreementKey": .string(agreement),
                "protocolVersion": .int(2), "bindingVersion": .int(1)])])]))
        case ("GET", "/v2/notifications"):
            // One reminder per section of 任务提醒, for the fixture target's synthetic coding session.
            return try json(.object(["events": .array([
                .object(["eventId": .string("notice-completed"), "targetId": .string(target), "sessionId": .string("session"),
                         "mode": .string("coding"), "kind": .string("completed"), "occurredAt": .string("2026-01-02T03:04:05Z")]),
                .object(["eventId": .string("notice-approval"), "targetId": .string(target), "sessionId": .string("session"),
                         "mode": .string("coding"), "kind": .string("approval"), "occurredAt": .string("2026-01-02T02:00:00.250Z")])]),
                "nextBefore": .int(0)]))
        case ("POST", "/v2/auth/request"):
            return try json(.object(["challengeId": .string(String(repeating: "a", count: 32))]))
        default:
            if method == "POST", path.hasPrefix("/v2/targets/"), path.hasSuffix("/open") { return try json(.object(["ready": .bool(true)])) }
            return (204, Data())
        }
    }
}

private final class FixtureSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock(); private var values: [String: Data] = [:]
    func read(account: String) -> Data? { lock.withLock { values[account] } }
    func insert(_ data: Data, account: String) throws { try lock.withLock { guard values[account] == nil else { throw PersistenceError.alreadyExists }; values[account] = data } }
    func write(_ data: Data, account: String) { lock.withLock { values[account] = data } }
    func remove(account: String) { lock.withLock { _ = values.removeValue(forKey: account) } }
}
private final class FixtureDraftFiles: DraftFileStore, @unchecked Sendable {
    private let lock = NSLock(); private var values: [DraftKey: Data] = [:]
    func read(_ key: DraftKey) -> Data? { lock.withLock { values[key] } }
    func write(_ data: Data, for key: DraftKey) { lock.withLock { values[key] = data } }
    func removeAll(bindingID: BindingID) { lock.withLock { values = values.filter { $0.key.bindingID != bindingID } } }
}

private actor FixtureConnection: ClientConnection {
    private var subscriptions: [UUID: AsyncStream<RemoteEvent>.Continuation] = [:]
    private var createdSessions: [String: [JSONValue]] = [:]
    private var createdMessages: [String: [JSONValue]] = [:]
    private var removedSessions: [String: Set<String>] = [:]
    private var nextSessionNumber: [String: Int] = [:]
    private var goals: [String: JSONValue] = [:]
    private var goalVersions: [String: String] = [:]
    private var currentProvider = "p1"
    private var messages: [JSONValue] = [
        .object(["id": .string("m1"), "role": .string("user"), "content": .string("请检查项目中的列表与无障碍。")]),
        .object(["id": .string("m2"), "role": .string("assistant"), "content": .string("# 检查结果\n\n已检查列表的稳定标识。\n\n```swift\nlet title = \"你好，UIKit\"\n```\n\n这是一条用于页面验证的合成消息。")]),
        .object(["id": .string("m3"), "role": .string("assistant"), "content": .string("长消息预览，打开后读取完整原文。"), "contentTruncated": .bool(true), "contentVersion": .string("v1"), "contentUtf8ByteCount": .int(180_000)])]
    private var interactions: [JSONValue] = [
        .object(["eventType": .string("approval.requested"), "payload": .object(["requestId": .string("approval-1"), "sessionId": .string("session"), "questionText": .string("是否允许运行合成检查？"), "decisions": .array([.object(["id": .string("allow_once"), "label": .string("允许一次")]), .object(["id": .string("deny"), "label": .string("拒绝")])])])]),
        .object(["eventType": .string("plan.execution.requested"), "payload": .object(["requestId": .string("plan-1"), "planText": .string("先检查，再运行测试。"), "actions": .array([.object(["id": .string("execute"), "label": .string("执行计划")])])])]),
        .object(["eventType": .string("tool.input.requested"), "payload": .object(["requestId": .string("tool-1"), "questions": .array([
            .object(["id": .string("format"), "question": .string("选择说明方式"), "isOther": .bool(false), "options": .array([
                .object(["value": .string("concise"), "label": .string("简洁说明")]),
                .object(["value": .string("detailed"), "label": .string("详细说明")])])]),
            .object(["id": .string("answer"), "question": .string("请输入合成项目名称")])])])])]
    private static let models: JSONValue = .array([.object(["modelId": .string("fixture-model"), "displayName": .string("测试模型"), "reasoningEfforts": .array([.string("medium"), .string("high")]), "defaultReasoningEffort": .string("medium")])])
    private var host: [String: JSONValue] = ["scope": .object(["hostName": .string("测试电脑"), "runtimeDisplayName": .string("合成环境")]), "models": models,
        "defaults": .object(["modelId": .string("fixture-model"), "reasoningEffort": .string("medium"), "approvalMode": .string("read-only")]),
        "customApproval": .object(["availablePermissions": .array([.object(["id": .string("read"), "displayName": .string("读取")])]), "enabledPermissions": .array([.string("read")]), "commandPrefixes": .array([])]),
        "official": .object(["modelReasoningSummary": .null, "modelVerbosity": .null, "serviceTier": .null, "webSearchMode": .null, "webSearchContextSize": .null, "viewImageToolEnabled": .null, "toolOutputTokenLimit": .null, "projectDocMaxBytes": .null])]
    private var sessionSettings: [String: JSONValue] = ["sessionId": .string("session"), "modelId": .string("fixture-model"), "reasoningEffort": .string("medium"), "approvalMode": .string("read-only"), "isPlanModeEnabled": .bool(false), "availableModels": models]
    func connect(binding: TrustedBinding, identity: DeviceIdentity) async throws {}
    func disconnect() { for stream in subscriptions.values { stream.finish() }; subscriptions = [:] }
    func states() -> AsyncStream<ConnectionState> { AsyncStream { $0.yield(.ready) } }
    func events() -> AsyncStream<RemoteEvent> {
        let id = UUID()
        return AsyncStream(bufferingPolicy: .bufferingOldest(64)) { continuation in
            subscriptions[id] = continuation
            continuation.onTermination = { [weak self] _ in Task { await self?.removeSubscription(id) } }
        }
    }
    private func removeSubscription(_ id: UUID) { subscriptions.removeValue(forKey: id) }
    private func emit(_ event: RemoteEvent) { for subscription in subscriptions.values { subscription.yield(event) } }
    func request(_ command: RemoteCommand) async throws -> RemoteEvent {
        let type = command.type, prefix = type.hasPrefix("office.") ? "office" : "coding"
        func response(_ event: String, _ payload: [String: JSONValue]) -> RemoteEvent { RemoteEvent(requestId: command.requestID, eventType: event, payload: .object(payload)) }
        switch type {
        case "host.capabilities.get": return response("host.capabilities.result", ["capabilities": .array([.string("conversation.messages.pagination.v1"), .string("conversation.message.contentChunks.v1"),
                                                                                                          .string("conversation.statistics.v1"), .string("conversation.goals.v1"),
                                                                                                          .string("authentication.providers.v1")])])
        case "interaction.pending.list": return response("interaction.pending.list.result", ["events": .array(interactions)])
        case "host.settings.get": return response("host.settings.result", host)
        case "host.settings.update":
            for (key, value) in command.payload.objectValue ?? [:] { host[key] = value }
            return response("host.settings.update.result", ["updated": .bool(true)])
        case "host.account.get":
            // An API configuration with a synthetic third-party quota (Android `ProviderUsage`).
            return response("host.account.result", ["available": .bool(false), "providerUsage": .object([
                "status": .string("ready"), "providerName": .string("合成提供商"), "queriedAtUtc": .string("2026-12-07T12:30:00Z"),
                "items": .array([.object(["planName": .string("按量套餐"), "remaining": .string("12.50"), "total": .string("100"), "unit": .string("USD")])])])])
        case "host.providers.list":
            func provider(_ id: String, _ name: String, _ kind: String, model: String, unavailable: JSONValue = .null) -> JSONValue {
                .object(["id": .string(id), "version": .string("v1"), "name": .string(name), "kind": .string(kind), "model": .string(model),
                         "accountLabel": .null, "current": .bool(id == currentProvider), "changed": .bool(false), "unavailableReason": unavailable])
            }
            return response("host.providers.list.result", ["reconnectRequired": .bool(false), "providers": .array([
                provider("p1", "合成提供商", "responses", model: "fixture-model"), provider("p2", "备用提供商", "anthropic", model: "backup-model"),
                provider("p3", "缺少密钥的提供商", "responses", model: "other-model", unavailable: .string("api_key_missing"))])])
        case "host.provider.apply":
            // A switch must name its operation and the version last read.
            guard command.operationID != nil, command.payload["expectedVersion"] == .string("v1"),
                  let id = command.payload["providerId"].stringValue else { throw TransportError.remote("invalid_command") }
            currentProvider = id
            return response("host.provider.apply.result", ["reconnected": .bool(true)])
        case "approval.respond", "plan.execution.respond", "tool.input.respond", "tool.input.cancel":
            let request = command.payload["requestId"]
            let kind = type.hasPrefix("approval") ? "approval" : type.hasPrefix("plan") ? "plan.execution" : "tool.input"
            guard let index = interactions.firstIndex(where: { $0["eventType"] == .string(kind + ".requested") && $0["payload"]["requestId"] == request }),
                  let pending = try PendingInteraction.parse(RemoteEvent(eventType: kind + ".requested", payload: interactions[index]["payload"])) else {
                throw TransportError.remote("request_not_found")
            }
            if type == "tool.input.respond" {
                guard let raw = command.payload["answers"].objectValue else { throw InteractionError.invalidAnswer }
                let answers = try raw.mapValues { value -> [String] in
                    guard let array = value.arrayValue else { throw InteractionError.invalidAnswer }
                    return try array.map { guard let text = $0.stringValue else { throw InteractionError.invalidAnswer }; return text }
                }
                _ = try pending.command(answers: answers)
                messages.append(.object(["id": .string(UUID().uuidString), "role": .string("assistant"),
                    "content": .string("已收到工具回答：\(answers["format"]?.first ?? "")；\(answers["answer"]?.first ?? "")")]))
                emit(RemoteEvent(eventType: "coding.message.delta", payload: .object(["sessionId": .string("session")])))
            } else if type == "tool.input.cancel" { _ = try pending.cancelCommand() }
            else { _ = try pending.command(choice: command.payload[kind == "approval" ? "decision" : "action"].stringValue ?? "") }
            interactions.remove(at: index)
            emit(RemoteEvent(eventType: kind + ".completed", payload: .object(["requestId": request])))
            return response(kind + ".response.result", ["requestId": request, "completed": .bool(true), "canceled": .bool(type.hasSuffix("cancel"))])
        default: break
        }
        if type.hasSuffix("workspaces.list") { return response(type + ".result", ["workspaces": .array([.object(["id": .string("workspace"), "name": .string(modeTitle(prefix) + "测试项目"), "path": .string("/synthetic/project")])])]) }
        if type.hasSuffix("sessions.list") { return response(type + ".result", ["sessions": .array(sessionRecords(mode: prefix))]) }
        if type.hasSuffix("session.create") {
            guard command.payload["workspaceId"] == .string("workspace"), let title = command.payload["title"].nonemptyString else {
                throw TransportError.remote("invalid_create")
            }
            let number = (nextSessionNumber[prefix] ?? 0) + 1
            nextSessionNumber[prefix] = number
            let id = "created-\(prefix)-\(number)"
            let created: JSONValue = .object(["id": .string(id), "workspaceId": .string("workspace"), "title": .string("主机确认：" + title), "updatedAt": Self.now()])
            createdSessions[prefix, default: []].append(created)
            createdMessages[id] = [.object(["id": .string(id + "-welcome"), "role": .string("assistant"), "content": .string("主机新会话：" + id)])]
            return response(prefix + ".session.created", ["session": created])
        }
        if type.hasSuffix("messages.list") {
            let sessionMessages = try sessionMessages(id: command.payload["sessionId"], mode: prefix)
            return response(type + ".result", ["messages": .array(sessionMessages), "generating": .bool(false), "historyRevision": .string("v1"), "tailConnected": .bool(true)])
        }
        if type.hasSuffix("message.content.read") {
            _ = try sessionMessages(id: command.payload["sessionId"], mode: prefix)
            return response(prefix + ".message.content.result", ["sessionId": command.payload["sessionId"], "messageId": command.payload["messageId"], "contentVersion": .string("v1"), "text": .string(String(repeating: "正文内容。\n", count: 11_250)), "loadedUtf8Bytes": .int(180_000), "totalUtf8Bytes": .int(180_000), "complete": .bool(true), "nextCursor": .null])
        }
        if type.hasSuffix("message.send") {
            var received: [String] = []
            if command.payload["inputItems"] != .null {
                guard let items = command.payload["inputItems"].arrayValue, !items.isEmpty, items.count <= 64 else {
                    throw TransportError.remote("invalid_input_items")
                }
                for item in items {
                    guard let type = item["type"].stringValue, let path = item["path"].stringValue,
                          (type == "mention" && path == "/synthetic/plugins") || (type == "skill" && path == "/synthetic/skills") else {
                        throw TransportError.remote("invalid_input_reference")
                    }
                    received.append(type + "|" + path)
                }
                guard Set(received).count == received.count else { throw TransportError.remote("duplicate_input_reference") }
            }
            var sessionMessages = try sessionMessages(id: command.payload["sessionId"], mode: prefix)
            sessionMessages.append(.object(["id": .string(UUID().uuidString), "role": .string("user"), "content": .string(command.payload["text"].stringValue ?? "（仅引用）")]))
            let result = received.isEmpty ? "合成主机已完成任务。" : "合成主机收到引用（\(received.count)）：" + received.joined(separator: "；")
            sessionMessages.append(.object(["id": .string(UUID().uuidString), "role": .string("assistant"), "content": .string(result)]))
            if command.payload["sessionId"] == .string("session") { messages = sessionMessages }
            else if let id = command.payload["sessionId"].stringValue { createdMessages[id] = sessionMessages }
            emit(RemoteEvent(eventType: prefix + ".message.delta", payload: .object(["sessionId": command.payload["sessionId"]])))
            return response(prefix + ".message.accepted", ["accepted": .bool(true)])
        }
        if type.hasSuffix("session.statistics.get") || type.contains(".session.goal.") {
            guard let id = command.payload["sessionId"].stringValue else { throw TransportError.remote("invalid_command") }
            let title = sessionRecords(mode: prefix).first { $0["id"] == .string(id) }?["title"] ?? .null
            var extra: [String: JSONValue] = [:]
            if type.hasSuffix("goal.set") || type.hasSuffix("goal.clear") {
                // Goal writes must carry the durable operation ID and the version last read.
                guard command.operationID != nil else { throw TransportError.remote("invalid_command") }
                guard command.payload["expectedGoalVersion"] == .string(goalVersions[id] ?? "none") else { throw TransportError.remote("goal_changed") }
                if type.hasSuffix("goal.set") {
                    let version = "v\((goalVersions.count + 1))-" + id
                    goals[id] = .object(["objective": command.payload["objective"], "status": .string("active"), "tokenBudget": command.payload["tokenBudget"],
                                         "tokensUsed": .int(0), "timeUsedSeconds": .int(0)])
                    goalVersions[id] = version
                    extra = ["goalSaved": .bool(true), "started": .bool(true)]
                } else {
                    goals.removeValue(forKey: id); goalVersions.removeValue(forKey: id)
                    extra = ["cleared": .bool(true)]
                }
            }
            var payload: [String: JSONValue] = ["sessionId": .string(id), "title": title, "threadId": .string("thread-" + id), "modelId": .string("fixture-model"),
                "createdAt": .string("2026-12-07T12:30:00Z"), "contextWindow": .int(200_000), "totalTokens": .int(12_345), "inputTokens": .string("10000"),
                "goalVersion": .string(goalVersions[id] ?? "none"), "goal": goals[id] ?? .null, "goalSupported": .bool(true), "canManageGoal": .bool(true)]
            payload.merge(extra) { $1 }
            // Like Windows, the answer names the operation, which retires its durable ID.
            return RemoteEvent(requestId: command.requestID, operationId: command.operationID, eventType: type + ".result", payload: .object(payload))
        }
        if type.hasSuffix("session.stop") { return response(type + ".result", ["stopped": .bool(true)]) }
        if type.hasSuffix("session.settings.get") { return response(prefix + ".session.settings.result", sessionSettings) }
        if type.hasSuffix("session.settings.update") { for (key, value) in command.payload.objectValue ?? [:] { sessionSettings[key] = value }; return response(type + ".result", ["sessionId": command.payload["sessionId"], "updated": .bool(true)]) }
        if type.contains("attachments.") {
            let plugin = type.contains("plugins"), kind = plugin ? "plugins" : "skills"
            return response(type + ".result", [kind: .array([.object(["type": .string(plugin ? "mention" : "skill"), "name": .string(plugin ? "合成插件" : "合成技能"), "path": .string("/synthetic/" + kind), "installed": .bool(true)])])])
        }
        if type.hasSuffix("session.fork") { return response(prefix + ".session.thread.operation.result", ["createdSession": conversation(title: command.payload["title"].stringValue), "accepted": .bool(true)]) }
        if type.hasSuffix("session.compact") { return response(prefix + ".session.thread.operation.result", ["accepted": .bool(true)]) }
        if type.hasSuffix("session.delete") {
            let sessionID = command.payload["sessionId"]
            _ = try sessionMessages(id: sessionID, mode: prefix)
            guard let id = sessionID.stringValue, command.payload["deleteLocalHistory"].boolValue != nil else {
                throw TransportError.remote("invalid_delete")
            }
            let title = sessionRecords(mode: prefix).first { $0["id"] == sessionID }?["title"].stringValue ?? id
            let deleteHistory = command.payload["deleteLocalHistory"].boolValue == true
            removedSessions[prefix, default: []].insert(id)
            createdSessions[prefix]?.removeAll { $0["id"] == sessionID }
            createdMessages.removeValue(forKey: id)
            // The host's record of the request, readable in the remaining synthetic session, so a
            // test can check which history choice reached the host for which session.
            messages.append(.object(["id": .string(UUID().uuidString), "role": .string("assistant"),
                "content": .string("主机已删除“\(title)”：" + (deleteHistory ? "删除本地历史" : "保留本地历史"))]))
            return response(prefix + ".session.operation.result", ["sessionId": sessionID, "action": .string("delete"), "removed": .bool(true)])
        }
        if ["rename", "archive", "delete"].contains(type.components(separatedBy: ".").last ?? "") { return response(prefix + (type.contains("workspace") ? ".workspace.operation.result" : ".session.operation.result"), ["updated": .bool(true), "removed": .bool(true)]) }
        throw TransportError.remote("unsupported_command")
    }
    private func sessionMessages(id: JSONValue, mode: String) throws -> [JSONValue] {
        guard sessionRecords(mode: mode).contains(where: { $0["id"] == id }) else { throw TransportError.remote("session_not_found") }
        if id == .string("session") { return messages }
        guard let id = id.stringValue, let values = createdMessages[id] else { throw TransportError.remote("session_not_found") }
        return values
    }
    private func sessionRecords(mode: String) -> [JSONValue] {
        ([conversation()] + (createdSessions[mode] ?? [])).filter { record in
            guard let id = record["id"].stringValue else { return false }
            return removedSessions[mode]?.contains(id) != true
        }
    }
    private func modeTitle(_ mode: String) -> String { mode == "coding" ? "编程" : "办公" }
    private static func now() -> JSONValue { .string(ISO8601DateFormatter().string(from: Date())) }
    private func conversation(title: String? = nil) -> JSONValue {
        .object(["id": .string("session"), "workspaceId": .string("workspace"), "title": .string(title ?? "合成会话"), "updatedAt": Self.now()])
    }
}
#endif
