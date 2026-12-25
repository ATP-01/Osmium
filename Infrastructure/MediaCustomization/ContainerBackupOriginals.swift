// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX ContainerOriginals.swift (GPL-3.0-only).
import Darwin
import Foundation

/// Stores verified original bytes alongside target files as `filename.bak` with
/// typed xattr metadata. Never overwrites an already-published original backup.
public enum ContainerBackupOriginals {
    private static let primaryAttribute = "me.atp12138.osmium.original"
    private static let legacyGestaltXAttribute = "com.huami.GestaltX.original"

    private struct Metadata: Codable {
        let version: Int
        let app: String
        let kind: String
        let path: String
        let hash: String
        var allowed: [String]
        let originallyAbsent: Bool?
    }

    public struct Backup: Sendable, Hashable {
        public let data: Data
        public let mode: mode_t
        public let protection: Int32?
        public let allowed: [String]
        public let originallyAbsent: Bool

        public init(
            data: Data,
            mode: mode_t,
            protection: Int32?,
            allowed: [String],
            originallyAbsent: Bool
        ) {
            self.data = data
            self.mode = mode
            self.protection = protection
            self.allowed = allowed
            self.originallyAbsent = originallyAbsent
        }

        public func matches(_ data: Data) -> Bool {
            self.data == data || allowed.contains(MediaDigest.sha256Hex(data))
        }
    }

    public static func read(
        in directory: Int32,
        name: String,
        app: String,
        kind: String,
        path: String,
        limit: Int
    ) throws -> Backup? {
        try withFile(in: directory, name: name) { fd in
            try decode(fd, app: app, kind: kind, path: path, limit: limit).0
        }
    }

    @discardableResult
    public static func prepare(
        in directory: Int32,
        name: String,
        app: String,
        kind: String,
        path: String,
        original: Data,
        mode: mode_t,
        protection: Int32?,
        current: Data,
        replacement: Data,
        limit: Int,
        legacyExpected: String? = nil,
        originallyAbsent: Bool = false
    ) throws -> Backup {
        guard (originallyAbsent ? original.isEmpty : !original.isEmpty),
              original.count <= limit,
              name.utf8.count + 4 <= 255,
              !name.contains("/"),
              !name.contains("\0")
        else {
            throw MediaCustomizationError.backupInvalid(path)
        }

        if let existing = try read(in: directory, name: name, app: app, kind: kind, path: path, limit: limit) {
            guard !originallyAbsent || existing.originallyAbsent else {
                throw MediaCustomizationError.backupInvalid(path)
            }
            guard existing.matches(current) else {
                throw MediaCustomizationError.backupInvalid(
                    "The target file was replaced externally; existing backup for \(path) was kept."
                )
            }
            let fd = openat(directory, name + ".bak", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw posixError() }
            defer { close(fd) }
            let (backup, old, attributeName) = try decode(fd, app: app, kind: kind, path: path, limit: limit)
            guard backup.data == existing.data else {
                throw MediaCustomizationError.backupInvalid(path)
            }
            var meta = old
            meta.allowed = Array(Set([MediaDigest.sha256Hex(current), MediaDigest.sha256Hex(replacement)])).sorted()
            try writeMetadata(meta, fd: fd, attribute: attributeName)
            guard fsync(fd) == 0 else { throw posixError() }
            guard let verified = try read(in: directory, name: name, app: app, kind: kind, path: path, limit: limit),
                  verified.data == backup.data,
                  verified.allowed == meta.allowed
            else {
                throw MediaCustomizationError.backupInvalid(path)
            }
            return verified
        }

        let temporary = ".Osmium-\(UUID().uuidString)"
        let fd = openat(directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw posixError() }
        defer {
            close(fd)
            unlinkat(directory, temporary, 0)
        }

        if !original.isEmpty {
            try writeAll(original, to: fd)
        }

        let hashes = legacyExpected.map { [MediaDigest.sha256Hex(original), $0] }
            ?? [MediaDigest.sha256Hex(current), MediaDigest.sha256Hex(replacement)]
        let meta = Metadata(
            version: 1,
            app: app,
            kind: kind,
            path: path,
            hash: MediaDigest.sha256Hex(original),
            allowed: Array(Set(hashes)).sorted(),
            originallyAbsent: originallyAbsent ? true : nil
        )
        guard fchmod(fd, mode) == 0 else { throw posixError() }
        #if os(iOS)
        if let protection {
            guard fcntl(fd, F_SETPROTECTIONCLASS, protection) == 0 else { throw posixError() }
        }
        #endif
        try writeMetadata(meta, fd: fd, attribute: primaryAttribute)
        guard fsync(fd) == 0 else { throw posixError() }
        guard linkat(directory, temporary, directory, name + ".bak", 0) == 0 else { throw posixError() }
        guard unlinkat(directory, temporary, 0) == 0 else { throw posixError() }

        guard let verified = try read(in: directory, name: name, app: app, kind: kind, path: path, limit: limit),
              verified.data == original
        else {
            throw MediaCustomizationError.backupInvalid(path)
        }
        return verified
    }

    public static func removeAbsentMarker(
        in directory: Int32,
        name: String,
        app: String,
        kind: String,
        path: String,
        limit: Int
    ) throws {
        guard let existing = try read(in: directory, name: name, app: app, kind: kind, path: path, limit: limit) else {
            return
        }
        guard existing.originallyAbsent else {
            throw MediaCustomizationError.backupInvalid("Refusing to remove non-absent original backup for \(path).")
        }
        if unlinkat(directory, name + ".bak", 0) != 0, errno != ENOENT {
            throw posixError()
        }
    }

    private static func withFile<T>(in directory: Int32, name: String, body: (Int32) throws -> T) throws -> T? {
        guard !name.isEmpty, !name.contains("/"), name.utf8.count + 4 <= 255 else {
            throw MediaCustomizationError.backupInvalid(name)
        }
        let fd = openat(directory, name + ".bak", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw posixError() }
        defer { close(fd) }
        return try body(fd)
    }

    private static func decode(
        _ fd: Int32,
        app: String,
        kind: String,
        path: String,
        limit: Int
    ) throws -> (Backup, Metadata, String) {
        var info = stat()
        var after = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_nlink == 1,
              info.st_size >= 0,
              info.st_size <= limit
        else {
            throw MediaCustomizationError.backupInvalid(path)
        }

        let (bytes, attributeName) = try readMetadataBytes(fd: fd, path: path)
        guard let meta = try? PropertyListDecoder().decode(Metadata.self, from: bytes),
              meta.version == 1,
              meta.app == app,
              meta.kind == kind,
              meta.path == path,
              meta.allowed.count <= 2,
              (meta.originallyAbsent == true ? info.st_size == 0 : info.st_size > 0)
        else {
            throw MediaCustomizationError.backupInvalid(path)
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count == info.st_size,
              MediaDigest.sha256Hex(data) == meta.hash,
              fstat(fd, &after) == 0,
              after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else {
            throw MediaCustomizationError.backupInvalid(path)
        }

        var protection: Int32?
        #if os(iOS)
        let value = fcntl(fd, F_GETPROTECTIONCLASS)
        if value >= 0 { protection = value }
        #endif

        let backup = Backup(
            data: data,
            mode: info.st_mode & 0o777,
            protection: protection,
            allowed: meta.allowed,
            originallyAbsent: meta.originallyAbsent == true
        )
        return (backup, meta, attributeName)
    }

    private static func readMetadataBytes(fd: Int32, path: String) throws -> (Data, String) {
        for attr in [primaryAttribute, legacyGestaltXAttribute] {
            let length = fgetxattr(fd, attr, nil, 0, 0, 0)
            if length > 0, length <= 8192 {
                var bytes = Data(count: length)
                let got = bytes.withUnsafeMutableBytes {
                    fgetxattr(fd, attr, $0.baseAddress, $0.count, 0, 0)
                }
                if got == length {
                    return (bytes, attr)
                }
            }
        }
        throw MediaCustomizationError.backupInvalid(path)
    }

    private static func writeMetadata(_ meta: Metadata, fd: Int32, attribute: String) throws {
        let bytes = try PropertyListEncoder().encode(meta)
        let result = bytes.withUnsafeBytes {
            fsetxattr(fd, attribute, $0.baseAddress, $0.count, 0, 0)
        }
        guard result == 0 else { throw posixError() }
    }

    private static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw posixError() }
                offset += count
            }
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
