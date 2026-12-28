import Foundation

enum DiagnosticStage: String, Codable, Sendable { case connection, pairing, request, storage, lifecycle, cloud }
enum DiagnosticOutcome: String, Codable, Sendable { case started, succeeded, failed, cancelled, retrying }
enum DiagnosticCode: String, Codable, Sendable {
    case network, timeout, trust, identityUnavailable, identityMissing, remote, invalidResponse, cancelled, storage, cloud
    /// Registering for Apple push (APNs or Cloud) failed.
    case push
    static func classify(_ error: any Error) -> Self {
        if let cloud = error as? CloudError { return cloud.isNetwork ? .network : .cloud }
        return switch error as? TransportError {
        case .network, .disconnected, .closed: .network
        case .cloud: .cloud
        case .timeout: .timeout
        case .trustFailure, .handshakeFailed: .trust
        case .identityUnavailable: .identityUnavailable
        case .identityMissing: .identityMissing
        case .remote: .remote
        case .cancelled: .cancelled
        default: error is PersistenceError ? .storage : .invalidResponse
        }
    }
}

/// Only closed enums and durations enter diagnostics; there is no free-text logging API.
actor Diagnostics {
    static let shared = Diagnostics()
    private let directory: URL
    private let fileLimit: Int
    private let fileCount: Int
    private var exports = Set<URL>()
    init(directory: URL? = nil, fileLimit: Int = 1_048_576, fileCount: Int = 5) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
        self.fileLimit = max(256, min(fileLimit, 1_048_576)); self.fileCount = max(1, min(fileCount, 5))
    }
    func record(stage: DiagnosticStage, outcome: DiagnosticOutcome, code: DiagnosticCode? = nil, milliseconds: Int? = nil) {
        do {
            try prepare()
            let event = Entry(time: Date(), stage: stage, outcome: outcome, code: code, milliseconds: milliseconds.map { max(0, min($0, 3_600_000)) })
            let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
            let line = try encoder.encode(event) + Data([10])
            let url = file(0)
            var data = FileManager.default.fileExists(atPath: url.path) ? try Data(contentsOf: url) : Data()
            if data.count + line.count > fileLimit {
                try rotate(); data = Data()
            }
            data.append(line)
            try data.write(to: url, options: [.atomic, .completeFileProtection])
            try exclude(url)
        } catch { /* Diagnostics must not disrupt task execution or write sensitive fallback logs. */ }
    }
    func export() throws -> URL {
        try prepare()
        var data = Data("MyCodex iOS diagnostics — schema 1\nNo conversation content, account identity, paths, URLs or credentials are recorded.\n".utf8)
        data.append(Data((Self.environmentHeader() + "\n").utf8))
        for index in (0..<fileCount).reversed() {
            let url = file(index)
            if FileManager.default.fileExists(atPath: url.path) {
                let fileData = try Data(contentsOf: url, options: .mappedIfSafe)
                guard fileData.count <= fileLimit else { throw PersistenceError.recordTooLarge }
                data.append(fileData)
            }
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MyCodex-diagnostics-\(UUID().uuidString).txt")
        try data.write(to: url, options: [.atomic, .completeFileProtection]); try exclude(url)
        exports.insert(url)
        return url
    }
    func removeExport(_ url: URL) {
        guard exports.remove(url) != nil else { return }
        try? FileManager.default.removeItem(at: url)
    }
    private func file(_ index: Int) -> URL { directory.appendingPathComponent("events-\(index).jsonl") }

    /// App version, build, OS and hardware model, like Android's report header. No identifiers.
    static func environmentHeader(bundle: Bundle = .main, now: Date = Date()) -> String {
        var system = utsname()
        uname(&system)
        let model = withUnsafeBytes(of: &system.machine) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let time = ISO8601DateFormatter().string(from: now)
        return "app=\(version) (\(build)) ios=\(os.majorVersion).\(os.minorVersion).\(os.patchVersion) model=\(model) exported=\(time)"
    }
    private func prepare() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        try exclude(directory)
    }
    private func exclude(_ url: URL) throws {
        var target = url; var values = URLResourceValues(); values.isExcludedFromBackup = true; try target.setResourceValues(values)
    }
    private func rotate() throws {
        let fm = FileManager.default
        let last = file(fileCount - 1)
        if fm.fileExists(atPath: last.path) { try fm.removeItem(at: last) }
        if fileCount > 1 {
            for index in stride(from: fileCount - 2, through: 0, by: -1) {
                let url = file(index)
                if fm.fileExists(atPath: url.path) { try fm.moveItem(at: url, to: file(index + 1)) }
            }
        }
    }
    private struct Entry: Codable { let time: Date; let stage: DiagnosticStage; let outcome: DiagnosticOutcome; let code: DiagnosticCode?; let milliseconds: Int? }
}
