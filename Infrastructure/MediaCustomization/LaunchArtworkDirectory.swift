// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX LaunchArtworkFiles.swift (GPL-3.0-only).
import Darwin
import Foundation

/// Pins an application's SplashBoard snapshot hierarchy via POSIX directory file
/// descriptors so symlinks cannot redirect launch-artwork writes.
public final class LaunchArtworkDirectory {
    public struct File: Sendable, Hashable {
        public let data: Data
        public let device: UInt64
        public let inode: UInt64
        public let mode: mode_t
        public let protection: Int32?

        public init(
            data: Data,
            device: UInt64,
            inode: UInt64,
            mode: mode_t,
            protection: Int32?
        ) {
            self.data = data
            self.device = device
            self.inode = inode
            self.mode = mode
            self.protection = protection
        }
    }

    public static let maximumFile = 20 * 1024 * 1024
    public static let maximumSlots = 16

    private let descriptors: [Int32]
    private let components: [String]
    private let identifier: String
    private var directory: Int32 { descriptors.last! }

    public init(container: URL, identifier: String) throws {
        self.identifier = identifier
        guard Self.validIdentifier(identifier) else {
            throw MediaCustomizationError.invalidIdentifier(identifier)
        }
        let parts = ["Library", "SplashBoard", "Snapshots", "\(identifier) - {DEFAULT GROUP}"]
        var handles: [Int32] = []
        do {
            let root = open(container.standardizedFileURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard root >= 0 else { throw Self.posixError() }
            handles.append(root)
            for part in parts {
                let child = openat(handles.last!, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                guard child >= 0 else { throw Self.posixError() }
                handles.append(child)
            }
        } catch {
            handles.forEach { close($0) }
            throw error
        }
        self.descriptors = handles
        self.components = parts
    }

    deinit {
        descriptors.forEach { close($0) }
    }

    public static func validIdentifier(_ identifier: String) -> Bool {
        identifier.contains(".")
            && identifier.utf8.count <= 255
            && identifier != "."
            && identifier != ".."
            && identifier.utf8.allSatisfy {
                (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 46
            }
    }

    public static func validName(_ name: String) -> Bool {
        !name.isEmpty
            && !name.hasPrefix(".")
            && !name.contains("/")
            && !name.contains("\\")
            && !name.contains("\0")
            && name.utf8.count <= 255
            && ["ktx", "png", "jpg", "jpeg"].contains((name as NSString).pathExtension.lowercased())
    }

    public func original(_ name: String) throws -> ContainerBackupOriginals.Backup? {
        guard Self.validName(name) else {
            throw MediaCustomizationError.invalidFileName(name)
        }
        try validateHierarchy()
        return try ContainerBackupOriginals.read(
            in: directory,
            name: name,
            app: identifier,
            kind: "launch",
            path: name,
            limit: Self.maximumFile
        )
    }

    public func backup(_ name: String, file: File, replacement: Data) throws {
        guard Self.validName(name) else {
            throw MediaCustomizationError.invalidFileName(name)
        }
        try validateHierarchy()
        _ = try ContainerBackupOriginals.prepare(
            in: directory,
            name: name,
            app: identifier,
            kind: "launch",
            path: name,
            original: file.data,
            mode: file.mode,
            protection: file.protection,
            current: file.data,
            replacement: replacement,
            limit: Self.maximumFile
        )
    }

    public func names() throws -> [String] {
        try validateHierarchy()
        let duplicate = dup(directory)
        guard duplicate >= 0 else { throw Self.posixError() }
        guard let stream = fdopendir(duplicate) else {
            close(duplicate)
            throw Self.posixError()
        }
        defer { closedir(stream) }
        rewinddir(stream)

        var names: [String] = []
        var count = 0
        errno = 0
        while let entry = readdir(stream) {
            count += 1
            guard count <= 256 else {
                throw MediaCustomizationError.artworkLimitsExceeded("Snapshot directory entry limit exceeded.")
            }
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
            }
            if Self.validName(name) {
                names.append(name)
            }
            errno = 0
        }
        guard errno == 0 else { throw Self.posixError() }
        guard names.count <= Self.maximumSlots else {
            throw MediaCustomizationError.artworkLimitsExceeded("More than \(Self.maximumSlots) snapshot slots found.")
        }
        return names.sorted()
    }

    public func read(_ name: String) throws -> File? {
        guard Self.validName(name) else {
            throw MediaCustomizationError.invalidFileName(name)
        }
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { return nil }
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }

        var info = stat()
        guard fstat(fd, &info) == 0 else { throw Self.posixError() }
        guard (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0,
              info.st_size <= Self.maximumFile
        else {
            throw MediaCustomizationError.fileChanged(name)
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Self.maximumFile + 1) ?? Data()
        var after = stat()
        guard data.count == info.st_size,
              fstat(fd, &after) == 0,
              after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else {
            throw MediaCustomizationError.fileChanged(name)
        }

        var protection: Int32?
        #if os(iOS)
        let value = fcntl(fd, F_GETPROTECTIONCLASS)
        if value >= 0 { protection = value }
        #endif

        return File(
            data: data,
            device: UInt64(UInt32(bitPattern: info.st_dev)),
            inode: UInt64(info.st_ino),
            mode: info.st_mode & 0o777,
            protection: protection
        )
    }

    public func replace(
        _ name: String,
        expected: File,
        data: Data,
        protection: Int32? = nil,
        mode: mode_t? = nil
    ) throws {
        guard data.count <= Self.maximumFile else {
            throw MediaCustomizationError.artworkLimitsExceeded("Rendered slot exceeds 20 MB limit.")
        }
        guard let current = try read(name),
              current.device == expected.device,
              current.inode == expected.inode,
              current.data == expected.data
        else {
            throw MediaCustomizationError.fileChanged(name)
        }
        try validateHierarchy()

        let temporary = ".Osmium-\(UUID().uuidString)"
        let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw Self.posixError() }
        defer {
            close(fd)
            unlinkat(directory, temporary, 0)
        }

        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(fd, base.advanced(by: offset), bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw Self.posixError() }
                offset += count
            }
        }
        guard fchmod(fd, mode ?? current.mode) == 0 else { throw Self.posixError() }
        #if os(iOS)
        if let value = protection ?? current.protection {
            guard fcntl(fd, F_SETPROTECTIONCLASS, value) == 0 else { throw Self.posixError() }
        }
        #endif
        guard fsync(fd) == 0 else { throw Self.posixError() }
        try validateHierarchy()

        guard let latest = try read(name),
              latest.inode == expected.inode,
              latest.device == expected.device,
              latest.data == expected.data
        else {
            throw MediaCustomizationError.fileChanged(name)
        }
        guard renameat(directory, temporary, directory, name) == 0 else { throw Self.posixError() }
        guard try read(name)?.data == data else {
            throw MediaCustomizationError.verificationFailed(path: name, detail: "Reread bytes differed.")
        }
    }

    private func validateHierarchy() throws {
        for (index, component) in components.enumerated() {
            var path = stat()
            var pinned = stat()
            guard fstatat(descriptors[index], component, &path, AT_SYMLINK_NOFOLLOW) == 0,
                  fstat(descriptors[index + 1], &pinned) == 0,
                  (path.st_mode & S_IFMT) == S_IFDIR,
                  path.st_dev == pinned.st_dev,
                  path.st_ino == pinned.st_ino
            else {
                throw MediaCustomizationError.fileChanged(component)
            }
        }
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}
