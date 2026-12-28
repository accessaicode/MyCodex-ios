import Foundation

enum SecureProtocolError: Error, Equatable, Sendable {
    case malformed, unsupportedVersion, invalidSignature, invalidKey, expired, routeMismatch
    case invalidState, invalidSequence, authenticationFailed, oversized
}

enum SecureProtocol {
    /// Outer handshake and frame version. Business payloads stay at schemaVersion 1.
    static let version: Int64 = 2
    static let maxPlaintextBytes = 1024 * 1024
    static let maxCiphertextBytes = maxPlaintextBytes + 16
    static let maxCiphertextChars = (maxCiphertextBytes * 4 + 2) / 3
    static let maxWireBytes = maxCiphertextChars + 64 * 1024
    static let maxSequence = UInt64(UInt32.max)
    // v2 role and direction labels. They name the protocol role, not the device platform.
    static let mobileRole = "controller"
    static let hostRole = "host"
    static let mobileDirection = "controller_to_host"
    static let hostDirection = "host_to_controller"
    static func encode(_ value: Data) -> String {
        value.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }
    static func decode(_ value: String, count: Int? = nil, maximum: Int = maxWireBytes) throws -> Data {
        guard value.utf8.count <= maximum, value.utf8.allSatisfy({
            (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
        }), value.utf8.count % 4 != 1 else { throw SecureProtocolError.malformed }
        let padded = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            + String(repeating: "=", count: (4 - value.utf8.count % 4) % 4)
        guard let data = Data(base64Encoded: padded), encode(data) == value,
              count == nil || data.count == count else { throw SecureProtocolError.malformed }
        return data
    }
    static func uuid(_ value: String) throws -> String {
        guard let parsed = UUID(uuidString: value), parsed.uuidString.lowercased() == value else {
            throw SecureProtocolError.malformed
        }
        return value
    }
    static func milliseconds(_ date: Date = Date()) -> Int64 { Int64(date.timeIntervalSince1970 * 1_000) }
}

struct WireRoute: Equatable, Sendable {
    let tenantId: String
    let hostId: String
    let deviceId: String
    func validate() throws {
        _ = try SecureProtocol.uuid(tenantId); _ = try SecureProtocol.uuid(hostId); _ = try SecureProtocol.uuid(deviceId)
    }
}

struct CanonicalWriter {
    private(set) var data = Data()
    init(domain: String? = nil) { if let domain { string(domain) } }
    mutating func bytes(_ value: Data) {
        precondition(value.count <= Int(UInt32.max))
        var length = UInt32(value.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(value)
    }
    mutating func string(_ value: String) { bytes(Data(value.utf8)) }
    mutating func int64(_ value: Int64) { uint64(UInt64(bitPattern: value)) }
    mutating func uint64(_ value: UInt64) {
        var big = value.bigEndian
        withUnsafeBytes(of: &big) { data.append(contentsOf: $0) }
    }
    static func field(_ value: Data) -> Data { var w = Self(); w.bytes(value); return w.data }
}

struct CanonicalReader {
    let data: Data
    private(set) var offset = 0
    mutating func bytes(min: Int = 0, max: Int) throws -> Data {
        let length = try unsigned(count: 4)
        guard length >= UInt64(min), length <= UInt64(max), length <= UInt64(data.count - offset) else {
            throw SecureProtocolError.malformed
        }
        let end = offset + Int(length)
        defer { offset = end }
        let startIndex = data.index(data.startIndex, offsetBy: offset)
        let endIndex = data.index(data.startIndex, offsetBy: end)
        return data.subdata(in: startIndex..<endIndex)
    }
    mutating func string(max: Int = 128) throws -> String {
        let bytes = try bytes(max: max * 4)
        guard let value = String(data: bytes, encoding: .utf8), value.count <= max else { throw SecureProtocolError.malformed }
        return value
    }
    mutating func int64() throws -> Int64 { Int64(bitPattern: try unsigned(count: 8)) }
    private mutating func unsigned(count: Int) throws -> UInt64 {
        guard count <= data.count - offset else { throw SecureProtocolError.malformed }
        var value: UInt64 = 0
        let startIndex = data.index(data.startIndex, offsetBy: offset)
        let endIndex = data.index(startIndex, offsetBy: count)
        for byte in data[startIndex..<endIndex] { value = value << 8 | UInt64(byte) }
        offset += count
        return value
    }
    func finish() throws { guard offset == data.count else { throw SecureProtocolError.malformed } }
}

/// Security messages accept only these JSON types. Duplicate fields and noncanonical integers
/// must be rejected before Foundation's keyed decoding could discard their representation.
indirect enum SecurityValue: Sendable, Equatable {
    case string(String), integer(Int64), object(SecurityObject), null
}
struct SecurityObject: Sendable, Equatable {
    var values: [String: SecurityValue]
    init(_ values: [String: SecurityValue]) { self.values = values }
    func exact(_ names: Set<String>) throws {
        guard Set(values.keys) == names else { throw SecureProtocolError.malformed }
    }
    func string(_ key: String, maximum: Int = 2048, allowEmpty: Bool = false) throws -> String {
        guard case .string(let s) = values[key], (allowEmpty || !s.isEmpty), s.utf8.count <= maximum else {
            throw SecureProtocolError.malformed
        }
        return s
    }
    func int(_ key: String) throws -> Int64 {
        guard case .integer(let n) = values[key] else { throw SecureProtocolError.malformed }; return n
    }
    func object(_ key: String) throws -> SecurityObject {
        guard case .object(let v) = values[key] else { throw SecureProtocolError.malformed }; return v
    }
    func bytes(_ key: String, count: Int? = nil, maximum: Int = 512, allowEmpty: Bool = false) throws -> Data {
        try SecureProtocol.decode(string(key, maximum: maximum, allowEmpty: allowEmpty), count: count, maximum: maximum)
    }
    func encoded() throws -> Data {
        func foundation(_ value: SecurityValue) -> Any {
            switch value {
            case .string(let v): v
            case .integer(let v): NSNumber(value: v)
            case .null: NSNull()
            case .object(let v): v.values.mapValues(foundation)
            }
        }
        return try JSONSerialization.data(withJSONObject: values.mapValues(foundation), options: [.sortedKeys, .withoutEscapingSlashes])
    }
    static func parse(_ data: Data, maximum: Int = 64 * 1024, depth: Int = 4) throws -> Self {
        guard data.count <= maximum else { throw SecureProtocolError.oversized }
        guard String(data: data, encoding: .utf8) != nil else { throw SecureProtocolError.malformed }
        var parser = SecurityJSONParser(input: Array(data), maximumDepth: depth)
        let result = try parser.object(depth: 1)
        parser.whitespace()
        guard parser.offset == parser.input.count else { throw SecureProtocolError.malformed }
        return result
    }
}

private struct SecurityJSONParser {
    let input: [UInt8]
    let maximumDepth: Int
    var offset = 0
    mutating func whitespace() { while offset < input.count && [9, 10, 13, 32].contains(input[offset]) { offset += 1 } }
    mutating func take(_ byte: UInt8) throws {
        guard offset < input.count, input[offset] == byte else { throw SecureProtocolError.malformed }; offset += 1
    }
    mutating func object(depth: Int) throws -> SecurityObject {
        guard depth <= maximumDepth else { throw SecureProtocolError.malformed }
        whitespace(); try take(123); whitespace()
        var result: [String: SecurityValue] = [:]
        if offset < input.count, input[offset] == 125 { offset += 1; return SecurityObject(result) }
        while true {
            let key = try string(); whitespace(); try take(58); whitespace()
            guard offset < input.count, result[key] == nil else { throw SecureProtocolError.malformed }
            let v: SecurityValue
            switch input[offset] {
            case 34: v = .string(try string())
            case 123: v = .object(try object(depth: depth + 1))
            case 110:
                for byte in Array("null".utf8) { try take(byte) }; v = .null
            case 45, 48...57: v = .integer(try integer())
            default: throw SecureProtocolError.malformed
            }
            result[key] = v; whitespace()
            guard offset < input.count else { throw SecureProtocolError.malformed }
            if input[offset] == 125 { offset += 1; return SecurityObject(result) }
            try take(44); whitespace()
        }
    }
    mutating func string() throws -> String {
        whitespace()
        let start = offset
        try take(34)
        var escaped = false
        while offset < input.count {
            let byte = input[offset]; offset += 1
            guard byte >= 32 else { throw SecureProtocolError.malformed }
            if escaped { escaped = false; continue }
            if byte == 92 { escaped = true; continue }
            if byte == 34 {
                guard let value = try? JSONDecoder().decode(String.self, from: Data(input[start..<offset])) else {
                    throw SecureProtocolError.malformed
                }
                return value
            }
        }
        throw SecureProtocolError.malformed
    }
    mutating func integer() throws -> Int64 {
        let start = offset
        if input[offset] == 45 { offset += 1 }
        while offset < input.count, (48...57).contains(input[offset]) { offset += 1 }
        let token = String(decoding: input[start..<offset], as: UTF8.self)
        guard let value = Int64(token), String(value) == token else { throw SecureProtocolError.malformed }
        return value
    }
}
