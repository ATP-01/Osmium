// SPDX-License-Identifier: GPL-3.0-only
import CryptoKit
import Darwin
import Foundation

/// Caller-supplied authorizer mapping each `AppearanceSystemLocation` to an authorized directory URL.
/// On device this wraps a SystemAccess lease; in tests it maps to temporary directories.
public struct ClosureLocationAuthorizer: AppearanceLocationAuthorizer {
    private let resolver: @Sendable (AppearanceSystemLocation) async throws -> URL

    public init(resolver: @escaping @Sendable (AppearanceSystemLocation) async throws -> URL) {
        self.resolver = resolver
    }

    public init(locations: [AppearanceSystemLocation: URL]) {
        self.resolver = { location in
            guard let url = locations[location] else {
                throw AppearanceError.authorizationFailed("No authorized directory configured for \(location.identifier).")
            }
            return url
        }
    }

    public func withAuthorizedRoot<T: Sendable>(
        for location: AppearanceSystemLocation,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let root = try await resolver(location).standardizedFileURL
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
            // Never used CarPlay wallpapers: the cache root simply
            // does not exist yet (ENOENT specifically — fileExists
            // also returns false on EACCES, which is a permission
            // failure and must not masquerade as an empty state).
            // listSlots maps this to an empty state; write paths
            // still throw it honestly.
            if location == .carPlayWallpaperCache {
                var st = stat()
                if stat(root.path, &st) != 0, errno == ENOENT {
                    throw AppearanceError.carPlayCacheNotFound
                }
            }
            throw AppearanceError.authorizationFailed("Authorized root does not exist or is not a directory: \(location.identifier)")
        }
        let values = try root.resourceValues(forKeys: [.isSymbolicLinkKey])
        guard values.isSymbolicLink != true else {
            throw AppearanceError.unsafePath(root.path)
        }
        return try await operation(root)
    }
}

enum AppearanceFileIO {
    static func sha256Hex(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Reads file data if present; returns `nil` strictly when absent.
    /// Empty files return `Data()` (not `nil`), and unreadable files throw.
    static func readOptional(at url: URL) throws -> Data? {
        do {
            return try Data(contentsOf: url, options: .uncached)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
    }

    /// Bounded variant (stage 15): streams with a cap so an
    /// oversized/corrupt file hits sizeLimitExceeded instead of
    /// jetsam. Absent still returns nil; empty returns Data().
    static func readOptional(at url: URL, maxBytes: Int) throws -> Data? {
        let handle: FileHandle
        do {
            handle = try FileHandle(forReadingFrom: url)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        } catch let error as NSError
            where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) {
            return nil
        }
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maxBytes {
            guard let chunk = try handle.read(
                upToCount: maxBytes + 1 - data.count), !chunk.isEmpty
            else { break }
            data.append(chunk)
        }
        guard data.count <= maxBytes else {
            throw AppearanceError.sizeLimitExceeded(limit: maxBytes, actual: data.count)
        }
        return data
    }

    static func readPlistDictionary(_ data: Data, at url: URL) throws -> [String: Any] {
        let value: Any
        do {
            value = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        } catch {
            throw AppearanceError.corruptFile("\(url.lastPathComponent): \(error.localizedDescription)")
        }
        guard let dict = value as? [String: Any] else {
            throw AppearanceError.corruptFile("\(url.lastPathComponent) is not a property list dictionary.")
        }
        return dict
    }

    static func encodeBinaryPlist(_ dictionary: [String: Any]) throws -> Data {
        let data = try PropertyListSerialization.data(fromPropertyList: dictionary, format: .binary, options: 0)
        guard data.starts(with: Data("bplist00".utf8)) else {
            throw AppearanceError.corruptFile("Encoded plist failed bplist00 signature validation.")
        }
        return data
    }

    /// Writes and independently rereads + verifies SHA-256 on disk.
    ///
    /// An existing destination is overwritten in place, preserving its
    /// inode, mode and owner: a staged temp file + rename in a privileged
    /// directory is not always covered by the granted extension and
    /// replaces the file SpringBoard/PosterBoard is watching. A new
    /// destination is created exclusively, then written in place.
    /// Callers journal and back up before calling, which is what makes
    /// the non-atomic in-place write recoverable.
    static func writeAtomicVerified(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager()
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)

        var st = stat()
        let exists = destinationURL.withUnsafeFileSystemRepresentation { ptr -> Bool in
            guard let ptr else { return false }
            return Darwin.lstat(ptr, &st) == 0
        }
        if exists {
            guard (st.st_mode & S_IFMT) == S_IFREG else {
                throw AppearanceError.unsafePath(destinationURL.path)
            }
            try writeInPlaceVerified(data, to: destinationURL)
            return
        }
        // Create-then-in-place: O_EXCL so a file that appeared meanwhile
        // is never clobbered, then the same verified in-place write.
        let fd = destinationURL.withUnsafeFileSystemRepresentation { ptr -> Int32 in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        }
        guard fd >= 0 else {
            let code = errno
            if code == EEXIST {
                try writeInPlaceVerified(data, to: destinationURL)
                return
            }
            throw AppearanceError.ioFailed(
                "create(\(destinationURL.lastPathComponent)): \(String(cString: strerror(code)))"
            )
        }
        Darwin.close(fd)
        try writeInPlaceVerified(data, to: destinationURL)
    }

    /// Overwrites an existing file in place (same inode/mode/owner, no
    /// symlink following) and independently rereads + verifies SHA-256.
    static func writeInPlaceVerified(_ data: Data, to targetURL: URL) throws {
        let expectedHash = sha256Hex(data)
        let fd = targetURL.withUnsafeFileSystemRepresentation { pathPtr -> Int32 in
            guard let pathPtr else { return -1 }
            return Darwin.open(pathPtr, O_WRONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else {
            let code = errno
            throw AppearanceError.ioFailed("open(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }

        var failure: Error?
        data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.pwrite(
                    fd,
                    base.advanced(by: offset),
                    rawBuffer.count - offset,
                    off_t(offset)
                )
                if written < 0 {
                    let code = errno
                    if code == EINTR { continue }
                    failure = AppearanceError.ioFailed(
                        "write(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))"
                    )
                    break
                }
                if written == 0 {
                    failure = AppearanceError.ioFailed("Short write (0 bytes) on \(targetURL.lastPathComponent).")
                    break
                }
                offset += written
            }
        }
        if failure == nil, Darwin.ftruncate(fd, off_t(data.count)) != 0 {
            let code = errno
            failure = AppearanceError.ioFailed(
                "ftruncate(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))"
            )
        }
        if failure == nil, Darwin.fsync(fd) != 0 {
            let code = errno
            failure = AppearanceError.ioFailed(
                "fsync(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))"
            )
        }
        let closeResult = Darwin.close(fd)
        if let failure {
            throw failure
        }
        if closeResult != 0 {
            let code = errno
            throw AppearanceError.ioFailed("close(\(targetURL.lastPathComponent)): \(String(cString: strerror(code)))")
        }

        let reread = try Data(contentsOf: targetURL, options: .uncached)
        let actualHash = sha256Hex(reread)
        guard reread.count == data.count, actualHash == expectedHash else {
            throw AppearanceError.ioFailed(
                "In-place verification mismatch for \(targetURL.lastPathComponent) (expected \(expectedHash.prefix(12)), actual \(actualHash.prefix(12)))."
            )
        }
    }

    static func removeIfPresent(at url: URL) throws {
        let fm = FileManager()
        if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }

    static func makeJSONEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeJSONDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

}

/// Per-file touched markers shared with an authorized-root closure, so
/// rollback knows exactly which files were attempted even when the
/// closure throws partway through. Flags are set before each write.
final class AppearanceTouchedFlags: @unchecked Sendable {
    private let lock = NSLock()
    private var names: Set<String> = []

    func mark(_ name: String) {
        lock.lock()
        names.insert(name)
        lock.unlock()
    }

    func contains(_ name: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return names.contains(name)
    }

    var isEmpty: Bool {
        lock.lock()
        defer { lock.unlock() }
        return names.isEmpty
    }
}

/// Bridges Appearance engines onto Osmium's `BlobStoreProtocol`, `VersionStoreProtocol`,
/// `JournalStoreProtocol`, and optional `TaskCoordinator` asset locks.
struct AppearanceJournalRecorder: Sendable {
    let persistence: AppearancePersistence

    func withLock<T: Sendable>(
        assetID: String,
        operation: @Sendable () async throws -> T
    ) async throws -> T {
        if let coordinator = persistence.coordinator {
            return try await coordinator.withAssetLock(for: assetID, operation: operation)
        }
        return try await operation()
    }

    func storeOptionalBlob(_ data: Data?) async throws -> (digest: String?, bytes: Int64) {
        guard let data else { return (nil, 0) }
        let record = try await persistence.blobStore.store(data: data)
        return (record.digest, record.bytes)
    }

    func recordVersion(
        assetID: String,
        primaryRelativePath: String,
        direction: VersionDirection,
        taskID: UUID,
        parentVersionID: UUID? = nil,
        entries: [VersionEntry],
        note: String?,
        pinIfFirst: Bool = false
    ) async throws -> VersionRecord {
        let existing = try await persistence.versionStore.versions(for: assetID)
        let resolvedParent = parentVersionID ?? existing.first?.id
        let pinned = pinIfFirst && existing.isEmpty
        let manifest = VersionManifest(
            versionID: UUID(),
            assetID: assetID,
            parentVersionID: resolvedParent,
            direction: direction,
            taskID: taskID,
            note: note,
            entries: entries
        )
        return try await persistence.versionStore.save(
            manifest: manifest,
            relativePath: primaryRelativePath,
            pinned: pinned
        )
    }

    func createPreparedJournal(
        taskID: UUID,
        assetID: String,
        relativePath: String,
        beforeExisted: Bool,
        beforeDigest: String?,
        beforeBytes: Int64,
        afterExisted: Bool,
        afterDigest: String?,
        afterBytes: Int64,
        backupVersionID: UUID
    ) async throws -> WriteTransactionJournal {
        let journal = WriteTransactionJournal(
            taskID: taskID,
            assetID: assetID,
            relativePath: relativePath,
            phase: .prepared,
            beforeExisted: beforeExisted,
            beforeHash: beforeDigest,
            beforeBytes: beforeBytes,
            afterExisted: afterExisted,
            afterHash: afterDigest,
            afterBytes: afterBytes,
            backupVersionID: backupVersionID,
            backupBlobDigest: beforeDigest,
            targetBlobDigest: afterDigest
        )
        try await persistence.journalStore.save(journal)
        return journal
    }

    func transition(
        _ journal: inout WriteTransactionJournal,
        to phase: TransactionPhase,
        needsManualResolution: Bool? = nil,
        recoveryDiagnosis: RecoveryDiagnosis? = nil,
        errorMessage: String? = nil
    ) async throws {
        journal.phase = phase
        if let needsManualResolution {
            journal.needsManualResolution = needsManualResolution
        }
        if let recoveryDiagnosis {
            journal.recoveryDiagnosis = recoveryDiagnosis
        }
        if let errorMessage {
            journal.errorMessage = errorMessage
        }
        journal.updatedAt = Date()
        try await persistence.journalStore.save(journal)
    }
}
