import Foundation

indirect enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), int(Int64), double(Double), bool(Bool), null

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Int64.self) { self = .int(v) }
        else if let v = try? c.decode(Double.self) { self = .double(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .int(let v): try c.encode(v)
        case .double(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    subscript(_ key: String) -> JSONValue { objectValue?[key] ?? .null }
    var objectValue: [String: JSONValue]? { if case .object(let v) = self { v } else { nil } }
    var arrayValue: [JSONValue]? { if case .array(let v) = self { v } else { nil } }
    var stringValue: String? { if case .string(let v) = self { v } else { nil } }
    var intValue: Int64? { if case .int(let v) = self { v } else { nil } }
    var boolValue: Bool? { if case .bool(let v) = self { v } else { nil } }
}

struct RemoteCommand: Sendable {
    let type: String
    let payload: JSONValue
    let requestID: String
    let operationID: String?
    let timeout: TimeInterval

    init(type: String, payload: JSONValue = .object([:]), requestID: String = "ios-request-" + UUID().uuidString.lowercased(), operationID: String? = nil, timeout: TimeInterval = 30) {
        self.type = type; self.payload = payload; self.requestID = requestID
        self.operationID = operationID; self.timeout = timeout
    }

    func encoded(deviceID: String) throws -> Data {
        guard !type.isEmpty, !requestID.isEmpty, payload.objectValue != nil else { throw TransportError.invalidResponse }
        var value: [String: JSONValue] = ["schemaVersion": .int(1), "payloadType": .string("remote.command"),
            "requestId": .string(requestID), "commandType": .string(type), "deviceId": .string(deviceID), "payload": payload]
        if let operationID { value["operationId"] = .string(operationID) }
        return try JSONEncoder().encode(JSONValue.object(value))
    }
}

struct RemoteEvent: Sendable, Equatable {
    let requestId: String?
    let operationId: String?
    let eventType: String
    let payload: JSONValue
    let errorCode: String?

    init(requestId: String? = nil, operationId: String? = nil, eventType: String, payload: JSONValue = .object([:]), errorCode: String? = nil) {
        self.requestId = requestId; self.operationId = operationId; self.eventType = eventType
        self.payload = payload; self.errorCode = errorCode
    }

    static func decode(_ data: Data, response: Bool) throws -> RemoteEvent {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: data) else {
            throw TransportError.invalidResponse
        }
        guard value["schemaVersion"].intValue == 1,
              value["payloadType"].stringValue == (response ? "remote.response" : "remote.event"),
              let type = value["eventType"].stringValue, !type.isEmpty,
              let payload = value["payload"].objectValue ?? value["result"].objectValue else { throw TransportError.invalidResponse }
        let request = value["requestId"].stringValue
        guard !response || !(request ?? "").isEmpty else { throw TransportError.invalidResponse }
        let error = value["errorCode"].stringValue ?? (["remote.error", "system.error"].contains(type) ? payload["code"]?.stringValue : nil)
        return RemoteEvent(requestId: request, operationId: value["operationId"].stringValue,
                           eventType: type, payload: .object(payload), errorCode: error.map(TransportError.safeCode))
    }
}

protocol RemoteGateway: Sendable {
    /// Returns the host's answer; an answer carrying an error code throws `TransportError.remote`.
    func request(_ command: RemoteCommand) async throws -> RemoteEvent
    func events() async -> AsyncStream<RemoteEvent>
    /// Returns the host's answer even when it carries an error code, so a caller can inspect it.
    func exchange(_ command: RemoteCommand) async throws -> RemoteEvent
}

extension RemoteGateway {
    func exchange(_ command: RemoteCommand) async throws -> RemoteEvent { try await request(command) }
}

enum TransportError: Error, LocalizedError, Sendable, Equatable {
    case disconnected, cancelled, timeout, network, invalidResponse, invalidEndpoint, trustFailure, handshakeFailed, queueFull, identityUnavailable, identityMissing
    case remote(String), closed(Int), cloud(Int, String)

    var errorDescription: String? {
        switch self {
        case .disconnected: "目标尚未连接。"
        case .cancelled: "操作已取消；已提交的远程操作可能仍在执行。"
        case .timeout: "主机响应超时，操作结果待确认，请先刷新主机状态。"
        case .network: "连接中断，操作结果待确认。"
        case .invalidResponse: "主机响应格式无法验证。"
        case .invalidEndpoint: "中继地址无效，请更新 MyCodex 手机版。"
        case .trustFailure: "连接身份验证失败。请在“我的电脑”核对配对状态后重试。"
        case .handshakeFailed: "安全握手失败。"
        case .queueFull: "连接处理队列已满，请重新连接并刷新状态。"
        case .identityUnavailable: "设备身份暂时无法访问，请解锁设备后重试。"
        case .identityMissing: "本机设备身份无法恢复，请退出账号后重新登录。"
        case .remote(let code): "主机未完成操作（\(Self.safeCode(code))）。"
        case .closed(let code): "连接已关闭（\(code)），请重新连接。"
        case .cloud(let status, let code): CloudError(status: status, code: code).userMessage
        }
    }

    /// The connection was tried but nobody answered, as when the target closed moments ago.
    var mayHaveMetClosedTarget: Bool {
        switch self {
        case .timeout, .network, .disconnected, .handshakeFailed, .closed: true
        default: false
        }
    }

    static func safeCode(_ value: String) -> String {
        guard (1...64).contains(value.utf8.count), value.utf8.allSatisfy({ (97...122).contains($0) || (48...57).contains($0) || $0 == 95 }) else { return "remote_error" }
        return value
    }
}
