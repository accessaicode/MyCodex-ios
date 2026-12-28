import Darwin
import Foundation

struct ProtectedDraftFiles: DraftFileStore {
    let directory: URL

    static func applicationDefault() -> ProtectedDraftFiles {
        let support = URL.applicationSupportDirectory
        return ProtectedDraftFiles(directory: support.appendingPathComponent("MyCodex/Drafts", isDirectory: true))
    }

    func read(_ key: DraftKey) throws -> Data? {
        let url = fileURL(key)
        guard let attributes = try attributesIfPresent(url) else { return nil }
        try verifyDirectory(directory)
        try verifyDirectory(url.deletingLastPathComponent())
        try verifyFile(url)
        guard let bytes = attributes[.size] as? NSNumber,
              bytes.intValue <= DraftStore.maximumRecordBytes else { throw PersistenceError.recordTooLarge }
        return try Data(contentsOf: url)
    }

    func write(_ data: Data, for key: DraftKey) throws {
        guard data.count <= DraftStore.maximumRecordBytes else { throw PersistenceError.recordTooLarge }
        try prepareDirectory(directory)
        let destination = fileURL(key)
        let parent = destination.deletingLastPathComponent()
        try prepareDirectory(parent)
        if try attributesIfPresent(destination) != nil { try verifyFile(destination) }
        let temporary = parent.appendingPathComponent(UUID().uuidString + ".pending")
        guard FileManager.default.createFile(atPath: temporary.path, contents: nil,
                                            attributes: fileAttributes) else {
            throw PersistenceError.protectionUnavailable
        }
        defer { try? FileManager.default.removeItem(at: temporary) }
        try excludeFromBackup(temporary)
        try verifyFile(temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw error
        }
        let result = temporary.withUnsafeFileSystemRepresentation { source in
            destination.withUnsafeFileSystemRepresentation { target in Darwin.rename(source!, target!) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        try verifyFile(destination)
        // Flush the directory entry as well as the file before allowing a network submission.
        let descriptor = Darwin.open(parent.path, O_RDONLY)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { Darwin.close(descriptor) }
        guard Darwin.fsync(descriptor) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    func removeAll(bindingID: BindingID) throws {
        let path = directory.appendingPathComponent(bindingID.storageKey, isDirectory: true)
        guard try attributesIfPresent(path) != nil else { return }
        try verifyDirectory(directory)
        try verifyDirectory(path)
        try FileManager.default.removeItem(at: path)
    }

    private func fileURL(_ key: DraftKey) -> URL {
        directory.appendingPathComponent(key.bindingID.storageKey, isDirectory: true)
            .appendingPathComponent(key.filename)
    }

    private var fileAttributes: [FileAttributeKey: Any] {
        var result: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if os(iOS)
        result[.protectionKey] = FileProtectionType.complete
        #endif
        return result
    }

    private func prepareDirectory(_ url: URL) throws {
        if try attributesIfPresent(url) != nil {
            try verifyDirectory(url)
            return
        }
        var attributes = fileAttributes
        attributes[.posixPermissions] = 0o700
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: attributes)
        try excludeFromBackup(url)
        try verifyDirectory(url)
    }

    private func excludeFromBackup(_ url: URL) throws {
        var mutable = url
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try mutable.setResourceValues(values)
    }

    private func verifyDirectory(_ url: URL) throws {
        try verify(url, expected: .typeDirectory)
    }

    private func verifyFile(_ url: URL) throws {
        try verify(url, expected: .typeRegular)
    }

    private func verify(_ url: URL, expected: FileAttributeType) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == expected,
              try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw PersistenceError.protectionUnavailable
        }
        // Simulator does not expose Data Protection attributes; physical iOS remains strict.
        #if os(iOS) && !targetEnvironment(simulator)
        guard attributes[.protectionKey] as? FileProtectionType == .complete else {
            throw PersistenceError.protectionUnavailable
        }
        #endif
    }

    private func attributesIfPresent(_ url: URL) throws -> [FileAttributeKey: Any]? {
        do { return try FileManager.default.attributesOfItem(atPath: url.path) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return nil
        }
    }
}
