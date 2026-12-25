// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX AppSoundFiles.swift (GPL-3.0-only).
import Darwin
import Foundation

/// Directory-relative app sound operations pinned via POSIX file descriptors so
/// target symlinks can never redirect reads or writes outside the authorized container.
public final class AppSoundDirectory {
    public static let maximumFile = SoundCodec.maximumFileBytes
    public static let extensions: Set<String> = SoundCodec.supportedExtensions

    private let root: Int32
    private let container: URL

    public init(container: URL) throws {
        self.container = container.standardizedFileURL
        let fd = open(self.container.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        self.root = fd
    }

    deinit {
        close(root)
    }

    public static func validPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let allowedLayout = (parts.count == 3 && parts[0] == "Library" && ["Sound", "Sounds"].contains(String(parts[1])))
            || (parts.count == 2 && ["Sound", "Sounds"].contains(String(parts[0])))
        return allowedLayout
            && path.utf8.count < 1024
            && !path.contains("\\")
            && !path.contains("\0")
            && parts.allSatisfy {
                !$0.isEmpty && $0 != "." && $0 != ".."
                    && !$0.hasPrefix(".Osmium-") && !$0.hasPrefix(".GestaltX-")
            }
            && extensions.contains((path as NSString).pathExtension.lowercased())
    }

    public func scan() throws -> AppSoundScanResult {
        var files: [AppSoundEntry] = []
        var partial = false

        func scanDirectory(_ parts: [String]) throws {
            var fd = dup(root)
            guard fd >= 0 else { throw Self.posixError() }
            for part in parts {
                let child = openat(fd, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                let failure = errno
                close(fd)
                if child < 0 {
                    if failure != ENOENT { partial = true }
                    return
                }
                fd = child
            }
            guard let stream = fdopendir(fd) else {
                close(fd)
                partial = true
                return
            }
            defer { closedir(stream) }
            var count = 0
            while true {
                try Task.checkCancellation()
                errno = 0
                guard let entry = readdir(stream) else {
                    if errno != 0 { partial = true }
                    break
                }
                count += 1
                guard count <= 1024, files.count < 512 else {
                    partial = true
                    return
                }
                let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
                let name = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: capacity) { String(cString: $0) }
                }
                let path = (parts + [name]).joined(separator: "/")
                guard !name.hasPrefix("."), Self.validPath(path) else { continue }
                var info = stat()
                guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                    partial = true
                    continue
                }
                guard (info.st_mode & S_IFMT) == S_IFREG,
                      info.st_size > 0,
                      info.st_size <= Self.maximumFile
                else {
                    continue
                }
                files.append(
                    AppSoundEntry(
                        path: path,
                        bytes: info.st_size,
                        device: UInt64(UInt32(bitPattern: info.st_dev)),
                        inode: UInt64(info.st_ino)
                    )
                )
            }
        }

        for candidate in [["Library", "Sounds"], ["Library", "Sound"], ["Sounds"], ["Sound"]] {
            try scanDirectory(candidate)
        }

        return AppSoundScanResult(
            files: files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending },
            partial: partial
        )
    }

    public func read(_ path: String) throws -> AppSoundFileSnapshot {
        try parent(path) { directory, name, _ in
            try read(name, in: directory)
        }
    }

    public func exists(_ path: String) throws -> Bool {
        try parent(path) { directory, name, _ in
            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                return true
            }
            if errno == ENOENT {
                return false
            }
            throw Self.posixError()
        }
    }

    public func original(_ path: String, app: String) throws -> ContainerBackupOriginals.Backup? {
        try parent(path) { directory, name, _ in
            try ContainerBackupOriginals.read(
                in: directory,
                name: name,
                app: app,
                kind: "audio",
                path: path,
                limit: Self.maximumFile
            )
        }
    }

    public func backup(_ path: String, app: String, file: AppSoundFileSnapshot, replacement: Data) throws {
        try parent(path) { directory, name, validate in
            try validate()
            _ = try ContainerBackupOriginals.prepare(
                in: directory,
                name: name,
                app: app,
                kind: "audio",
                path: path,
                original: file.data,
                mode: mode_t(file.mode),
                protection: file.protection,
                current: file.data,
                replacement: replacement,
                limit: Self.maximumFile
            )
        }
    }

    public func createNamedSound(_ name: String, app: String, data: Data) throws {
        let path = "Library/Sounds/" + name
        guard !name.hasPrefix("."),
              Self.validPath(path),
              !data.isEmpty,
              data.count <= Self.maximumFile
        else {
            throw MediaCustomizationError.invalidFileName(name)
        }

        try parent(path, createDirectories: true) { directory, leaf, validate in
            func checkAbsent() throws {
                try validate()
                var info = stat()
                if fstatat(directory, leaf, &info, AT_SYMLINK_NOFOLLOW) == 0 {
                    throw MediaCustomizationError.fileAlreadyExists(path)
                }
                guard errno == ENOENT else { throw Self.posixError() }
            }

            try checkAbsent()
            _ = try ContainerBackupOriginals.prepare(
                in: directory,
                name: leaf,
                app: app,
                kind: "audio",
                path: path,
                original: Data(),
                mode: 0o644,
                protection: nil,
                current: Data(),
                replacement: data,
                limit: Self.maximumFile,
                originallyAbsent: true
            )

            let temporary = ".Osmium-\(UUID().uuidString)"
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            guard fd >= 0 else { throw Self.posixError() }
            defer {
                close(fd)
                unlinkat(directory, temporary, 0)
            }
            try Self.writeAll(data, to: fd)
            guard fsync(fd) == 0 else { throw Self.posixError() }
            try checkAbsent()
            guard linkat(directory, temporary, directory, leaf, 0) == 0 else { throw Self.posixError() }
            let reread = try read(leaf, in: directory)
            guard reread.data == data else {
                throw MediaCustomizationError.verificationFailed(path: path, detail: "Reread bytes differed.")
            }
        }
    }

    public func removeAddedSound(_ path: String, expected: AppSoundFileSnapshot, app: String) throws {
        try parent(path) { directory, name, validate in
            try validate()
            let current = try read(name, in: directory)
            guard current.device == expected.device,
                  current.inode == expected.inode,
                  current.data == expected.data
            else {
                throw MediaCustomizationError.fileChanged(path)
            }
            guard unlinkat(directory, name, 0) == 0 else { throw Self.posixError() }

            var info = stat()
            if fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
                throw MediaCustomizationError.verificationFailed(path: path, detail: "File still exists after removal.")
            }

            try? ContainerBackupOriginals.removeAbsentMarker(
                in: directory,
                name: name,
                app: app,
                kind: "audio",
                path: path,
                limit: Self.maximumFile
            )
        }
    }

    public func replace(
        _ path: String,
        expected: AppSoundFileSnapshot,
        data: Data,
        mode: mode_t? = nil,
        protection: Int32? = nil
    ) throws {
        guard !data.isEmpty, data.count <= Self.maximumFile else {
            throw MediaCustomizationError.audioLimitsExceeded("Replacement data exceeds 32 MB or is empty.")
        }

        try parent(path) { directory, name, validate in
            func check() throws {
                try validate()
                let current = try read(name, in: directory)
                guard current.device == expected.device,
                      current.inode == expected.inode,
                      current.data == expected.data
                else {
                    throw MediaCustomizationError.fileChanged(path)
                }
            }

            try check()
            let temporary = ".Osmium-\(UUID().uuidString)"
            let fd = openat(directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard fd >= 0 else { throw Self.posixError() }
            defer {
                close(fd)
                unlinkat(directory, temporary, 0)
            }
            try Self.writeAll(data, to: fd)
            guard fchmod(fd, mode ?? mode_t(expected.mode)) == 0 else { throw Self.posixError() }
            #if os(iOS)
            if let value = protection ?? expected.protection {
                guard fcntl(fd, F_SETPROTECTIONCLASS, value) == 0 else { throw Self.posixError() }
            }
            #endif
            guard fsync(fd) == 0 else { throw Self.posixError() }
            try check()
            guard renameat(directory, temporary, directory, name) == 0 else { throw Self.posixError() }
            let reread = try read(name, in: directory)
            guard reread.data == data else {
                throw MediaCustomizationError.verificationFailed(path: path, detail: "Reread bytes differed.")
            }
        }
    }

    private func parent<T>(
        _ path: String,
        createDirectories: Bool = false,
        operation: (Int32, String, () throws -> Void) throws -> T
    ) throws -> T {
        guard Self.validPath(path) else {
            throw MediaCustomizationError.invalidPath(path)
        }
        let components = path.split(separator: "/").map(String.init)
        var handles = [root]
        defer { handles.dropFirst().forEach { close($0) } }

        for part in components.dropLast() {
            if createDirectories, mkdirat(handles.last!, part, 0o755) != 0, errno != EEXIST {
                throw Self.posixError()
            }
            let fd = openat(handles.last!, part, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw Self.posixError() }
            handles.append(fd)
        }

        func validate() throws {
            var current = stat()
            var pinned = stat()
            guard lstat(container.path, &current) == 0,
                  fstat(root, &pinned) == 0,
                  (current.st_mode & S_IFMT) == S_IFDIR,
                  current.st_dev == pinned.st_dev,
                  current.st_ino == pinned.st_ino
            else {
                throw MediaCustomizationError.fileChanged(path)
            }
            for (index, part) in components.dropLast().enumerated() {
                guard fstatat(handles[index], part, &current, AT_SYMLINK_NOFOLLOW) == 0,
                      fstat(handles[index + 1], &pinned) == 0,
                      (current.st_mode & S_IFMT) == S_IFDIR,
                      current.st_dev == pinned.st_dev,
                      current.st_ino == pinned.st_ino
                else {
                    throw MediaCustomizationError.fileChanged(path)
                }
            }
        }

        try validate()
        return try operation(handles.last!, components.last!, validate)
    }

    private func read(_ name: String, in directory: Int32) throws -> AppSoundFileSnapshot {
        let fd = openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw Self.posixError() }
        defer { close(fd) }

        var info = stat()
        var after = stat()
        guard fstat(fd, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size > 0,
              info.st_size <= Self.maximumFile
        else {
            throw MediaCustomizationError.fileChanged(name)
        }

        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let data = try handle.read(upToCount: Self.maximumFile + 1) ?? Data()
        guard data.count == info.st_size,
              fstat(fd, &after) == 0,
              after.st_size == info.st_size,
              after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec,
              after.st_ctimespec.tv_sec == info.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == info.st_ctimespec.tv_nsec
        else {
            throw MediaCustomizationError.fileChanged(name)
        }

        var protection: Int32?
        #if os(iOS)
        let value = fcntl(fd, F_GETPROTECTIONCLASS)
        if value >= 0 { protection = value }
        #endif

        return AppSoundFileSnapshot(
            data: data,
            device: UInt64(UInt32(bitPattern: info.st_dev)),
            inode: UInt64(info.st_ino),
            mode: UInt16(info.st_mode & 0o777),
            protection: protection
        )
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
