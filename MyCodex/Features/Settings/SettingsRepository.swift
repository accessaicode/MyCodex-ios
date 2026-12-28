import Foundation

struct ModelChoice: Sendable, Equatable {
    let id: String
    let name: String
    let efforts: [String]
    let defaultEffort: String?
    static func parse(_ values: JSONValue) throws -> [Self] {
        guard let array = values.arrayValue, array.count <= 1000 else { throw TransportError.invalidResponse }
        return try array.map { value in
            guard let id = value["modelId"].stringValue, !id.isEmpty, let efforts = value["reasoningEfforts"].arrayValue,
                  efforts.allSatisfy({ $0.stringValue != nil }) else { throw TransportError.invalidResponse }
            return Self(id: id, name: value["displayName"].stringValue ?? id, efforts: efforts.compactMap(\.stringValue), defaultEffort: value["defaultReasoningEffort"].stringValue)
        }
    }
}

struct HostSettingsSnapshot: Sendable {
    let raw: JSONValue
    let models: [ModelChoice]
    init(_ raw: JSONValue) throws {
        guard raw["scope"].objectValue != nil, raw["defaults"]["modelId"].stringValue != nil,
              raw["defaults"]["approvalMode"].stringValue != nil,
              raw["defaults"].objectValue?["reasoningEffort"] != nil,
              raw["customApproval"]["availablePermissions"].arrayValue != nil,
              raw["customApproval"]["enabledPermissions"].arrayValue != nil,
              raw["customApproval"]["commandPrefixes"].arrayValue != nil else { throw TransportError.invalidResponse }
        models = try ModelChoice.parse(raw["models"])
        self.raw = raw
    }
}

struct SessionSettingsSnapshot: Sendable {
    let raw: JSONValue
    let models: [ModelChoice]
    init(_ raw: JSONValue, sessionID: String) throws {
        guard raw["sessionId"].stringValue == sessionID, raw["isPlanModeEnabled"].boolValue != nil else { throw TransportError.invalidResponse }
        self.raw = raw
        models = try ModelChoice.parse(raw["availableModels"])
    }
}

struct SettingsRepository: Sendable {
    let gateway: any RemoteGateway
    func loadHost() async throws -> HostSettingsSnapshot {
        try HostSettingsSnapshot(await response(type: "host.settings.get", expected: "host.settings.result"))
    }
    func saveHost(changes: [String: [String: JSONValue]]) async throws -> HostSettingsSnapshot {
        guard !changes.isEmpty else { return try await loadHost() }
        let current = try await loadHost()
        let payload = try Self.hostUpdate(current: current, changes: changes)
        let result = try await response(type: "host.settings.update", payload: payload, expected: "host.settings.update.result")
        guard result["updated"].boolValue == true else { throw TransportError.remote("settings_not_updated") }
        return try await loadHost()
    }
    static func hostUpdate(current: HostSettingsSnapshot, changes: [String: [String: JSONValue]]) throws -> JSONValue {
        let fields = ["defaults": ["modelId", "reasoningEffort", "approvalMode"],
                      "customApproval": ["enabledPermissions", "commandPrefixes"],
                      "official": ["modelReasoningSummary", "modelVerbosity", "serviceTier", "webSearchMode", "webSearchContextSize", "viewImageToolEnabled", "toolOutputTokenLimit", "projectDocMaxBytes"]]
        var payload: [String: JSONValue] = [:]
        for (section, edits) in changes where !edits.isEmpty {
            guard let required = fields[section], edits.keys.allSatisfy(required.contains),
                  let latest = current.raw[section].objectValue,
                  required.allSatisfy({ latest[$0] != nil }) else { throw TransportError.invalidResponse }
            var merged = Dictionary(uniqueKeysWithValues: required.map { ($0, latest[$0]!) })
            for (key, value) in edits { merged[key] = value }
            if section == "defaults", let changed = edits["modelId"] {
                guard let id = changed.stringValue, current.models.contains(where: { $0.id == id }) else { throw TransportError.remote("model_unavailable") }
            }
            if section == "customApproval" {
                for key in required {
                    guard let values = merged[key]?.arrayValue, values.allSatisfy({ $0.stringValue != nil }) else { throw TransportError.invalidResponse }
                }
            }
            if section == "official" {
                // Older hosts require these two explicit nulls even though current hosts ignore them.
                merged["modelContextWindow"] = .null; merged["modelAutoCompactTokenLimit"] = .null
            }
            payload[section] = .object(merged)
        }
        guard !payload.isEmpty else { throw TransportError.invalidResponse }
        return .object(payload)
    }

    func loadSession(mode: RemoteMode, sessionID: String) async throws -> SessionSettingsSnapshot {
        try SessionSettingsSnapshot(await response(type: mode.command("session.settings.get"), payload: .object(["sessionId": .string(sessionID)]), expected: mode.command("session.settings.result")), sessionID: sessionID)
    }
    func saveSession(mode: RemoteMode, sessionID: String, changes: [String: JSONValue]) async throws -> SessionSettingsSnapshot {
        guard !changes.isEmpty else { return try await loadSession(mode: mode, sessionID: sessionID) }
        let current = try await loadSession(mode: mode, sessionID: sessionID)
        let modelFields = ["modelId", "reasoningEffort", "approvalMode"]
        guard changes.keys.allSatisfy({ modelFields.contains($0) || $0 == "isPlanModeEnabled" }) else { throw TransportError.invalidResponse }
        var payload: [String: JSONValue] = ["sessionId": .string(sessionID)]
        if modelFields.contains(where: { changes[$0] != nil }) {
            for key in modelFields { payload[key] = changes[key] ?? current.raw[key] }
        }
        if let plan = changes["isPlanModeEnabled"] { guard plan.boolValue != nil else { throw TransportError.invalidResponse }; payload["isPlanModeEnabled"] = plan }
        let result = try await response(type: mode.command("session.settings.update"), payload: .object(payload), expected: mode.command("session.settings.update.result"))
        guard result["updated"].boolValue == true, result["sessionId"].stringValue == sessionID else { throw TransportError.remote("settings_not_updated") }
        return try await loadSession(mode: mode, sessionID: sessionID)
    }

    func account() async throws -> JSONValue {
        // Windows may query a third-party provider first, so this waits 60 s like Android; a timed-out
        // request does not close the connection.
        let value = try await response(type: "host.account.get", payload: .object(["includeProviderUsage": .bool(true)]),
                                       expected: "host.account.result", timeout: 60)
        guard value["available"].boolValue != nil else { throw TransportError.invalidResponse }
        _ = try ProviderUsage.parse(value["providerUsage"])
        return value
    }

    private func response(type: String, payload: JSONValue = .object([:]), expected: String, timeout: TimeInterval = 30) async throws -> JSONValue {
        let event = try await gateway.request(RemoteCommand(type: type, payload: payload, timeout: timeout))
        if let code = event.errorCode { throw TransportError.remote(code) }
        guard event.eventType == expected, event.payload.objectValue != nil else { throw TransportError.invalidResponse }
        return event.payload
    }
}
