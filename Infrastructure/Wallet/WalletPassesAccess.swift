// SPDX-License-Identifier: GPL-3.0-only
//
// WalletPassesAccess.swift
// Authorized Passes root adapter and POSIX-verified regular-file I/O adapter.
//
// Safety invariants adapted from:
// - Facet (https://github.com/huami1314/Facet, commit 9880db5aa71475079dbf92211567cc44ece6e1f0):
//   Sources/Core/CardStore.swift, Sources/Core/StoredFile.swift
// - GestaltX (https://github.com/huami1314/GestaltX, commit 8f811f943467579aef7e79800cc0151a1a1c2fcc):
//   GestaltX/ContainerOriginals.swift (O_NOFOLLOW, S_IFREG, short-write & fsync checks)

import Darwin
import Foundation

// MARK: - Authorized Directory Root Provider

/// Caller-supplied authorized root URL provider.
/// Supports both a `Passes` directory containing `Cards/` and a direct `Cards` directory.
/// On iOS Simulator, `origin` is never treated as a real-device Passes root.
public struct DirectoryWalletPassesRootAccess: WalletPassesRootAccess, Sendable {
    public let authorizedRootURL: URL
    public let origin: WalletRootOrigin
    public let deviceID: String

    public init(
        authorizedRootURL: URL,
        origin: WalletRootOrigin = .authorizedFixtureRoot(label: "caller-directory"),
        deviceID: String = "local-device"
    ) {
        self.authorizedRootURL = authorizedRootURL.standardizedFileURL
        self.origin = origin
        self.deviceID = deviceID
    }

    public func acquireCardsRoot(forWrite: Bool) async throws -> WalletAuthorizedRootLease {
        let canonicalRoot = authorizedRootURL.resolvingSymlinksInPath().standardizedFileURL
        var isDir: ObjCBool = false
        let fm = FileManager()
        guard fm.fileExists(atPath: canonicalRoot.path, isDirectory: &isDir), isDir.boolValue else {
            throw WalletError.capabilityUnavailable(.passesRootNotFound(path: canonicalRoot.path))
        }

        // If caller passed a `Passes` root containing a real `Cards` subdirectory, descend into `Cards`.
        let cardsCandidate = canonicalRoot.appendingPathComponent("Cards", isDirectory: true)
        var cardsIsDir: ObjCBool = false
        let cardsRoot: URL
        let passesRoot: URL
        if fm.fileExists(atPath: cardsCandidate.path, isDirectory: &cardsIsDir), cardsIsDir.boolValue {
            var st = stat()
            guard Darwin.lstat(cardsCandidate.path, &st) == 0,
                  (st.st_mode & S_IFMT) == S_IFDIR
            else {
                throw WalletError.nonRegularFileDetected(path: cardsCandidate.path)
            }
            cardsRoot = cardsCandidate.standardizedFileURL
            passesRoot = canonicalRoot
        } else {
            cardsRoot = canonicalRoot
            passesRoot = canonicalRoot.deletingLastPathComponent().standardizedFileURL
        }

        // Verify actual listability (permission check).
        do {
            _ = try fm.contentsOfDirectory(atPath: cardsRoot.path)
        } catch {
            throw WalletError.capabilityUnavailable(
                .permissionDenied(detail: error.localizedDescription)
            )
        }

        if forWrite && Darwin.access(cardsRoot.path, W_OK) != 0 {
            let code = errno
            throw WalletError.capabilityUnavailable(
                .permissionDenied(detail: "Cards root not writable (\(code)): \(String(cString: strerror(code)))")
            )
        }

        return WalletAuthorizedRootLease(
            cardsRootURL: cardsRoot,
            passesRootURL: passesRoot,
            origin: origin,
            deviceID: deviceID
        )
    }

    public func releaseCardsRoot(_ lease: WalletAuthorizedRootLease) async {
        // Caller-managed directory URL requires no external XPC lease teardown.
    }
}

// MARK: - POSIX-Verified Local File Access Adapter

public struct LocalWalletFileAccessAdapter: WalletFileAccessAdapter, Sendable {
    public init() {}

    public func listDirectoryNames(at directoryURL: URL, within rootURL: URL) async throws -> [String] {
        let validated = try validatePath(directoryURL, within: rootURL, requireExistingDirectory: true)
        let fm = FileManager()
        do {
            return try fm.contentsOfDirectory(atPath: validated.path).sorted()
        } catch {
            throw WalletError.ioFailed("Failed to list directory \(validated.lastPathComponent): \(error.localizedDescription)")
        }
    }

    public func statItem(at url: URL, within rootURL: URL) async throws -> WalletFileStat {
        let validated = try validatePath(url, within: rootURL, requireExistingDirectory: false)
        var st = stat()
        let result = Darwin.lstat(validated.path, &st)
        if result != 0 {
            if errno == ENOENT {
                return .absent
            }
            let code = errno
            throw WalletError.ioFailed("lstat failed (\(code)): \(String(cString: strerror(code)))")
        }
        let fileType = st.st_mode & S_IFMT
        return WalletFileStat(
            existed: true,
            isRegularFile: fileType == S_IFREG,
            isDirectory: fileType == S_IFDIR,
            isSymbolicLink: fileType == S_IFLNK,
            size: Int64(st.st_size),
            posixPermissions: UInt16(st.st_mode & 0o777),
            fileID: "\(st.st_dev):\(st.st_ino)",
            modificationDate: Date(
                timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec)
                    + TimeInterval(st.st_mtimespec.tv_nsec) / 1_000_000_000
            )
        )
    }

    public func readRegularFile(at url: URL, within rootURL: URL) async throws -> Data? {
        try readFileInternal(at: url, within: rootURL, uncached: false)
    }

    public func readRegularFile(
        at url: URL, within rootURL: URL, maxBytes: Int
    ) async throws -> Data? {
        try readFileInternal(at: url, within: rootURL, uncached: false, maxBytes: maxBytes)
    }

    public func rereadRegularFileUncached(at url: URL, within rootURL: URL) async throws -> Data? {
        try readFileInternal(at: url, within: rootURL, uncached: true)
    }

    private static func writeAll(_ data: Data, to fd: Int32, name: String) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress, rawBuffer.count > 0 else {
                return
            }
            var offset = 0
            while offset < rawBuffer.count {
                let written = Darwin.write(fd, baseAddress.advanced(by: offset), rawBuffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let code = errno
                    throw WalletError.ioFailed("Write failed (\(code)): \(String(cString: strerror(code)))")
                }
                if written == 0 {
                    throw WalletError.ioFailed("Short write (0 bytes written) for \(name).")
                }
                offset += written
            }
        }
    }

    public func writeRegularFileAtomically(
        data: Data,
        to url: URL,
        within rootURL: URL,
        permissions: UInt16?
    ) async throws {
        let validated = try validatePath(url, within: rootURL, requireExistingDirectory: false)
        let parentURL = validated.deletingLastPathComponent()
        _ = try validatePath(parentURL, within: rootURL, requireExistingDirectory: true)

        // If destination exists, refuse non-regular files (symlinks, directories, FIFOs).
        var existingStat = stat()
        var existed = false
        if Darwin.lstat(validated.path, &existingStat) == 0 {
            existed = true
            guard (existingStat.st_mode & S_IFMT) == S_IFREG else {
                throw WalletError.nonRegularFileDetected(path: validated.path)
            }
        } else if errno != ENOENT {
            let code = errno
            throw WalletError.ioFailed("lstat target failed (\(code)): \(String(cString: strerror(code)))")
        }

        let effectiveMode: mode_t = mode_t((permissions ?? 0o644) & 0o777)

        // Existing target: overwrite in place, preserving inode
        // (upstream Facet). The sandbox extension may not cover
        // creating/renaming files inside a .pkpass bundle, so
        // temp+rename can fail where in-place succeeds.
        if existed {
            let fd = Darwin.open(validated.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else {
                let code = errno
                throw WalletError.ioFailed("Failed to open existing file (\(code)): \(String(cString: strerror(code)))")
            }
            defer { _ = Darwin.close(fd) }
            // lstat->open race guard: same inode, still regular.
            var openedStat = stat()
            guard Darwin.fstat(fd, &openedStat) == 0,
                  (openedStat.st_mode & S_IFMT) == S_IFREG,
                  openedStat.st_dev == existingStat.st_dev,
                  openedStat.st_ino == existingStat.st_ino else {
                throw WalletError.nonRegularFileDetected(path: validated.path)
            }
            // Snapshot original bytes via the same fd (path read could
            // race a swap): in-place write is not atomic, and without
            // a snapshot there is no rollback, so fail before mutating.
            let originalSize = Int(openedStat.st_size)
            var original = Data(count: originalSize)
            let readCount = original.withUnsafeMutableBytes { buffer in
                Darwin.pread(fd, buffer.baseAddress, originalSize, 0)
            }
            guard readCount == originalSize else {
                let code = errno
                throw WalletError.ioFailed("snapshot read failed (\(code)): \(String(cString: strerror(code)))")
            }
            let originalMode = openedStat.st_mode & 0o777
            do {
                try Self.writeAll(data, to: fd, name: validated.lastPathComponent)
                if Darwin.ftruncate(fd, off_t(data.count)) != 0 {
                    let code = errno
                    throw WalletError.ioFailed("ftruncate failed (\(code)): \(String(cString: strerror(code)))")
                }
                if permissions != nil, Darwin.fchmod(fd, effectiveMode) != 0 {
                    let code = errno
                    throw WalletError.ioFailed("fchmod failed (\(code)): \(String(cString: strerror(code)))")
                }
                if Darwin.fsync(fd) != 0 {
                    let code = errno
                    throw WalletError.ioFailed("fsync failed (\(code)): \(String(cString: strerror(code)))")
                }
            } catch {
                // Verified rollback: bytes + mode must match the
                // snapshot, otherwise say so instead of pretending
                // the pass is intact.
                var rollbackOK = Darwin.lseek(fd, 0, SEEK_SET) >= 0
                if rollbackOK {
                    do {
                        try Self.writeAll(original, to: fd, name: validated.lastPathComponent)
                    } catch { rollbackOK = false }
                }
                if Darwin.ftruncate(fd, off_t(original.count)) != 0 { rollbackOK = false }
                if Darwin.fchmod(fd, originalMode) != 0 { rollbackOK = false }
                if Darwin.fsync(fd) != 0 { rollbackOK = false }
                if rollbackOK {
                    var check = Data(count: original.count)
                    let n = check.withUnsafeMutableBytes { buffer in
                        Darwin.pread(fd, buffer.baseAddress, original.count, 0)
                    }
                    rollbackOK = n == original.count && check == original
                }
                if !rollbackOK {
                    throw WalletError.ioFailed(
                        "Write failed and rollback could not restore \(validated.lastPathComponent); pass may be torn. Original error: \(error.localizedDescription)")
                }
                throw error
            }
            return
        }

        let tempName = ".osmium-wallet-\(UUID().uuidString).tmp"
        let tempURL = parentURL.appendingPathComponent(tempName, isDirectory: false)

        let fd = Darwin.open(
            tempURL.path,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            effectiveMode
        )
        guard fd >= 0 else {
            let code = errno
            throw WalletError.ioFailed("Failed to create temp file (\(code)): \(String(cString: strerror(code)))")
        }

        var closed = false
        var renamed = false
        defer {
            if !closed {
                _ = Darwin.close(fd)
            }
            if !renamed {
                _ = Darwin.unlink(tempURL.path)
            }
        }

        try Self.writeAll(data, to: fd, name: validated.lastPathComponent)

        if Darwin.fchmod(fd, effectiveMode) != 0 {
            let code = errno
            throw WalletError.ioFailed("fchmod failed (\(code)): \(String(cString: strerror(code)))")
        }
        if Darwin.fsync(fd) != 0 {
            let code = errno
            throw WalletError.ioFailed("fsync failed (\(code)): \(String(cString: strerror(code)))")
        }
        _ = Darwin.close(fd)
        closed = true

        if Darwin.rename(tempURL.path, validated.path) != 0 {
            let code = errno
            throw WalletError.ioFailed("Atomic rename failed (\(code)): \(String(cString: strerror(code)))")
        }
        renamed = true

        // Best-effort parent directory fsync for metadata durability.
        let dirFD = Darwin.open(parentURL.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        if dirFD >= 0 {
            _ = Darwin.fsync(dirFD)
            _ = Darwin.close(dirFD)
        }
    }

    public func removeRegularFileIfPresent(at url: URL, within rootURL: URL) async throws {
        let validated = try validatePath(url, within: rootURL, requireExistingDirectory: false)
        var st = stat()
        if Darwin.lstat(validated.path, &st) != 0 {
            if errno == ENOENT {
                return
            }
            let code = errno
            throw WalletError.ioFailed("lstat before remove failed (\(code)): \(String(cString: strerror(code)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WalletError.nonRegularFileDetected(path: validated.path)
        }
        if Darwin.unlink(validated.path) != 0 && errno != ENOENT {
            let code = errno
            throw WalletError.ioFailed("unlink failed (\(code)): \(String(cString: strerror(code)))")
        }
    }

    // MARK: - Internal POSIX Helpers

    private func readFileInternal(at url: URL, within rootURL: URL, uncached: Bool, maxBytes: Int? = nil) throws -> Data? {
        let validated = try validatePath(url, within: rootURL, requireExistingDirectory: false)
        let fd = Darwin.open(validated.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        if fd < 0 {
            let code = errno
            if code == ENOENT {
                return nil
            }
            if code == ELOOP {
                throw WalletError.nonRegularFileDetected(path: validated.path)
            }
            throw WalletError.ioFailed("open failed (\(code)): \(String(cString: strerror(code)))")
        }
        defer { _ = Darwin.close(fd) }

        if uncached {
            _ = Darwin.fcntl(fd, F_NOCACHE, 1)
        }

        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let code = errno
            throw WalletError.ioFailed("fstat failed (\(code)): \(String(cString: strerror(code)))")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw WalletError.nonRegularFileDetected(path: validated.path)
        }

        let expectedSize = Int(st.st_size)
        if let maxBytes, expectedSize > maxBytes {
            return nil
        }
        guard expectedSize >= 0 else {
            throw WalletError.ioFailed("Negative file size for \(validated.lastPathComponent).")
        }
        if expectedSize == 0 {
            return Data()
        }

        var data = Data()
        data.reserveCapacity(expectedSize)
        var buffer = [UInt8](repeating: 0, count: min(max(expectedSize, 4096), 65536))

        while true {
            let count = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.read(fd, base, raw.count)
            }
            if count < 0 {
                if errno == EINTR { continue }
                let code = errno
                throw WalletError.ioFailed("read failed (\(code)): \(String(cString: strerror(code)))")
            }
            if count == 0 {
                break
            }
            data.append(buffer, count: count)
            if let maxBytes, data.count > maxBytes {
                return nil
            }
        }

        return data
    }

    /// Ensures `url` stays strictly inside `rootURL` and that no path component below `rootURL`
    /// is a symbolic link.
    private func validatePath(
        _ url: URL,
        within rootURL: URL,
        requireExistingDirectory: Bool
    ) throws -> URL {
        let canonicalRoot = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let rootPath = canonicalRoot.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"

        // Normalize target path relative to canonical root when target was constructed via non-canonical root.
        let standardizedURL = url.standardizedFileURL
        let candidatePath: String
        if standardizedURL.path == rootPath || standardizedURL.path.hasPrefix(rootPrefix) {
            candidatePath = standardizedURL.path
        } else {
            let originalRootPath = rootURL.standardizedFileURL.path
            let originalPrefix = originalRootPath.hasSuffix("/") ? originalRootPath : originalRootPath + "/"
            if standardizedURL.path == originalRootPath {
                candidatePath = rootPath
            } else if standardizedURL.path.hasPrefix(originalPrefix) {
                let suffix = String(standardizedURL.path.dropFirst(originalPrefix.count))
                candidatePath = canonicalRoot.appendingPathComponent(suffix).standardizedFileURL.path
            } else {
                throw WalletError.pathOutsideAuthorizedRoot(path: standardizedURL.path)
            }
        }

        guard candidatePath == rootPath || candidatePath.hasPrefix(rootPrefix) else {
            throw WalletError.pathOutsideAuthorizedRoot(path: candidatePath)
        }

        // Walk each component below canonicalRoot with lstat to reject any symlink traversal.
        if candidatePath != rootPath {
            let relative = String(candidatePath.dropFirst(rootPrefix.count))
            let components = relative.split(separator: "/").map(String.init)
            var current = canonicalRoot
            for (index, component) in components.enumerated() {
                if component == "." || component == ".." || component.contains("\0") {
                    throw WalletError.pathOutsideAuthorizedRoot(path: candidatePath)
                }
                current.appendPathComponent(component)
                var st = stat()
                if Darwin.lstat(current.path, &st) == 0 {
                    let isLast = index == components.count - 1
                    let mode = st.st_mode & S_IFMT
                    if mode == S_IFLNK {
                        throw WalletError.nonRegularFileDetected(path: current.path)
                    }
                    if !isLast && mode != S_IFDIR {
                        throw WalletError.nonRegularFileDetected(path: current.path)
                    }
                    if isLast && requireExistingDirectory && mode != S_IFDIR {
                        throw WalletError.nonRegularFileDetected(path: current.path)
                    }
                } else if errno == ENOENT {
                    if requireExistingDirectory {
                        throw WalletError.ioFailed("Directory not found: \(current.path)")
                    }
                    // Remaining leaf component may not exist yet (e.g. creating a cache invalidation file).
                    if index < components.count - 1 {
                        throw WalletError.ioFailed("Parent directory does not exist: \(current.path)")
                    }
                } else {
                    let code = errno
                    throw WalletError.ioFailed("lstat failed (\(code)): \(String(cString: strerror(code)))")
                }
            }
        } else if requireExistingDirectory {
            var st = stat()
            guard Darwin.lstat(rootPath, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
                throw WalletError.nonRegularFileDetected(path: rootPath)
            }
        }

        return URL(fileURLWithPath: candidatePath)
    }
}
