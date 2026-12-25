import CryptoKit
import Darwin
import Foundation
import os

enum POSIXFileHelpers {
    static let copyChunkSize = 256 * 1024
    static let containerMetadataPlistName = ".com.apple.mobile_container_manager.metadata.plist"

    // MARK: - Path Normalization & Validation

    /// Normalizes Apple's documented `/var` and `/tmp` aliases to `/private/...`
    /// and trims trailing slashes without resolving arbitrary symlinks.
    static func canonicalVarPath(_ rawPath: String) -> String {
        var path = rawPath
        while path.count > 1 && path.hasSuffix("/") {
            path.removeLast()
        }
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        if path == "/tmp" || path.hasPrefix("/tmp/") {
            return "/private" + path
        }
        return path
    }

    static func isValidAbsolutePathGrammar(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.count >= 2, !path.contains("\0") else {
            return false
        }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2 else { return false }
        for part in parts.dropFirst() {
            if part.isEmpty || part == "." || part == ".." {
                return false
            }
        }
        return true
    }

    static func parentPath(of path: String) -> String {
        let ns = path as NSString
        return ns.deletingLastPathComponent
    }

    static func lastPathComponent(of path: String) -> String {
        let ns = path as NSString
        return ns.lastPathComponent
    }

    static func appendingComponent(_ component: String, to dir: String) -> String {
        if dir == "/" {
            return "/" + component
        }
        if dir.hasSuffix("/") {
            return dir + component
        }
        return dir + "/" + component
    }

    static func isDescendant(_ candidate: String, of ancestor: String) -> Bool {
        let c = canonicalVarPath(candidate)
        let a = canonicalVarPath(ancestor)
        if c == a { return true }
        let prefix = a.hasSuffix("/") ? a : a + "/"
        return c.hasPrefix(prefix)
    }

    // MARK: - Stat & Identity Helpers

    static func isRegularFile(_ mode: mode_t) -> Bool {
        (mode & S_IFMT) == S_IFREG
    }

    static func isDirectory(_ mode: mode_t) -> Bool {
        (mode & S_IFMT) == S_IFDIR
    }

    static func isSymlink(_ mode: mode_t) -> Bool {
        (mode & S_IFMT) == S_IFLNK
    }

    static func lstatItem(at path: String) -> stat? {
        var st = stat()
        let rc = path.withCString { Darwin.lstat($0, &st) }
        return rc == 0 ? st : nil
    }

    static func lstatItemWithErrno(at path: String) -> (stat: stat?, errno: Int32) {
        var st = stat()
        let rc = path.withCString { Darwin.lstat($0, &st) }
        if rc == 0 {
            return (st, 0)
        }
        return (nil, errno)
    }

    static func fstatItem(fd: Int32) -> stat? {
        var st = stat()
        return Darwin.fstat(fd, &st) == 0 ? st : nil
    }

    static func fstatatNoFollow(dirFD: Int32, name: String) -> (stat: stat?, errno: Int32) {
        var st = stat()
        let rc = name.withCString { Darwin.fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }
        if rc == 0 {
            return (st, 0)
        }
        return (nil, errno)
    }

    static func sameObject(_ a: stat, _ b: stat) -> Bool {
        a.st_dev == b.st_dev && a.st_ino == b.st_ino
    }

    static func identity(from st: stat) -> FileIdentity {
        FileIdentity(
            device: st.st_dev,
            inode: st.st_ino,
            fileType: UInt16(st.st_mode & S_IFMT)
        )
    }

    static func identityMatches(_ expected: FileIdentity?, stat st: stat) -> Bool {
        guard let expected else { return true }
        return expected == identity(from: st)
    }

    static func versionStamp(from st: stat) -> FileVersionStamp {
        FileVersionStamp(
            device: st.st_dev,
            inode: st.st_ino,
            size: st.st_size,
            modifiedSec: st.st_mtimespec.tv_sec,
            modifiedNsec: st.st_mtimespec.tv_nsec,
            changedSec: st.st_ctimespec.tv_sec,
            changedNsec: st.st_ctimespec.tv_nsec
        )
    }

    static func allocatedSize(from st: stat) -> UInt64 {
        st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : 0
    }

    static func date(from ts: timespec) -> Date {
        Date(timeIntervalSince1970: Double(ts.tv_sec) + Double(ts.tv_nsec) / 1_000_000_000.0)
    }

    static func errorMessage(for code: Int32) -> String {
        if let cstr = strerror(code) {
            return String(cString: cstr)
        }
        return "errno \(code)"
    }

    static func mapErrno(_ code: Int32, path: String? = nil) -> FileOperationError {
        switch code {
        case ENOENT, ENOTDIR:
            return .itemNotFound(path ?? "")
        case EEXIST:
            return .alreadyExists(path ?? "")
        case EACCES, EPERM:
            return .permissionDenied(path ?? "")
        case EINVAL:
            return .invalidPath(path ?? "")
        default:
            return .ioFailed(path: path, errno: code, message: errorMessage(for: code))
        }
    }

    // MARK: - Symlink-Safe Directory & File Descriptor Opening

    /// Verifies that no ancestor directory along `path` is a symbolic link
    /// (after canonicalizing `/var` and `/tmp`).
    static func verifyNoSymlinkAncestors(of rawPath: String) throws {
        let path = canonicalVarPath(rawPath)
        guard isValidAbsolutePathGrammar(path) else {
            throw FileOperationError.invalidPath(rawPath)
        }
        let parts = path.split(separator: "/")
        var current = ""
        for part in parts {
            current += "/" + part
            let (st, err) = lstatItemWithErrno(at: current)
            if let st {
                if isSymlink(st.st_mode) {
                    throw FileOperationError.pathTraversalDetected(current)
                }
            } else if err == ENOENT {
                // Remaining components do not exist yet; ancestors verified.
                return
            } else {
                throw mapErrno(err, path: current)
            }
        }
    }

    static func openDirectoryNoFollow(at rawPath: String) -> (fd: Int32, errno: Int32) {
        let path = canonicalVarPath(rawPath)
        let fd = path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        if fd < 0 {
            return (-1, errno)
        }
        return (fd, 0)
    }

    static func openRegularNoFollow(at rawPath: String, flags: Int32, mode: mode_t = 0) -> (fd: Int32, errno: Int32) {
        let path = canonicalVarPath(rawPath)
        if (flags & O_TRUNC) != 0 {
            return (-1, EINVAL)
        }
        let (existing, statErr) = lstatItemWithErrno(at: path)
        if let existing {
            if !isRegularFile(existing.st_mode) {
                return (-1, EINVAL)
            }
        } else if statErr != ENOENT || (flags & O_CREAT) == 0 {
            return (-1, statErr)
        }
        let combinedFlags = flags | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
        let fd: Int32
        if (flags & O_CREAT) != 0 {
            fd = path.withCString { Darwin.open($0, combinedFlags, mode) }
        } else {
            fd = path.withCString { Darwin.open($0, combinedFlags) }
        }
        if fd < 0 {
            return (-1, errno)
        }
        guard let st = fstatItem(fd: fd), isRegularFile(st.st_mode) else {
            let err = errno != 0 ? errno : EINVAL
            Darwin.close(fd)
            return (-1, err)
        }
        return (fd, 0)
    }

    static func readLinkTarget(at rawPath: String) -> String? {
        let path = canonicalVarPath(rawPath)
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
        let length = path.withCString { cPath in
            buffer.withUnsafeMutableBufferPointer { buf in
                Darwin.readlink(cPath, buf.baseAddress, Int(PATH_MAX))
            }
        }
        guard length > 0 else { return nil }
        return buffer.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return nil }
            return FileManager().string(withFileSystemRepresentation: base, length: length)
        }
    }

    static func syncDirectory(fd: Int32) -> Bool {
        Darwin.fsync(fd) == 0
    }

    static func syncDirectory(at rawPath: String) -> Bool {
        let (fd, _) = openDirectoryNoFollow(at: rawPath)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        return Darwin.fsync(fd) == 0
    }

    static func listDirectoryNames(at rawPath: String) throws -> [String] {
        let path = canonicalVarPath(rawPath)
        guard let dir = path.withCString({ Darwin.opendir($0) }) else {
            throw mapErrno(errno, path: path)
        }
        defer { Darwin.closedir(dir) }

        let fm = FileManager()
        var names: [String] = []
        while let entry = Darwin.readdir(dir) {
            let namlen = Int(entry.pointee.d_namlen)
            let name: String = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: namlen + 1) { cstr in
                    fm.string(withFileSystemRepresentation: cstr, length: namlen)
                }
            }
            if name == "." || name == ".." { continue }
            names.append(name)
        }
        return names
    }

    // MARK: - Low-level Read / Write Loops

    static func writeAll(fd: Int32, bytes: UnsafePointer<UInt8>, count: Int) -> Int32 {
        var offset = 0
        while offset < count {
            let written = Darwin.write(fd, bytes.advanced(by: offset), count - offset)
            if written < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if written == 0 {
                return EIO
            }
            offset += written
        }
        return 0
    }

    static func writeDataAll(fd: Int32, data: Data) -> Int32 {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return writeAll(fd: fd, bytes: base, count: data.count)
        }
    }

    static func preadAll(fd: Int32, buffer: UnsafeMutablePointer<UInt8>, count: Int, offset: off_t) -> Int32 {
        var done = 0
        var pos = offset
        while done < count {
            let n = Darwin.pread(fd, buffer.advanced(by: done), count - done, pos)
            if n < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if n == 0 {
                return EIO
            }
            done += n
            pos += off_t(n)
        }
        return 0
    }

    static func pwriteAll(fd: Int32, bytes: UnsafePointer<UInt8>, count: Int, offset: off_t) -> Int32 {
        var done = 0
        var pos = offset
        while done < count {
            let n = Darwin.pwrite(fd, bytes.advanced(by: done), count - done, pos)
            if n < 0 {
                if errno == EINTR { continue }
                return errno
            }
            if n == 0 {
                return EIO
            }
            done += n
            pos += off_t(n)
        }
        return 0
    }

    static func readSome(fd: Int32, buffer: UnsafeMutablePointer<UInt8>, maxLength: Int) -> Int {
        while true {
            let n = Darwin.read(fd, buffer, maxLength)
            if n < 0 && errno == EINTR { continue }
            return n
        }
    }

    // MARK: - Staged Durable File Copy & Xattr Preservation

    static func listXattrNames(at rawPath: String) throws -> [String] {
        let path = canonicalVarPath(rawPath)
        var size = path.withCString { Darwin.listxattr($0, nil, 0, XATTR_NOFOLLOW) }
        if size < 0 {
            let err = errno
            if err == ENOTSUP || err == EOPNOTSUPP { return [] }
            throw FileOperationError.xattrFailed(path: path, name: "*", errno: err)
        }
        if size == 0 { return [] }

        for _ in 0..<4 {
            var buffer = [CChar](repeating: 0, count: size)
            let got = path.withCString { cPath in
                buffer.withUnsafeMutableBufferPointer { buf in
                    Darwin.listxattr(cPath, buf.baseAddress, buf.count, XATTR_NOFOLLOW)
                }
            }
            if got >= 0 {
                var result: [String] = []
                var start = 0
                for idx in 0..<got where buffer[idx] == 0 {
                    if idx > start {
                        let slice = buffer[start..<idx].map { UInt8(bitPattern: $0) }
                        if let name = String(bytes: slice, encoding: .utf8) {
                            result.append(name)
                        }
                    }
                    start = idx + 1
                }
                return result.sorted()
            }
            if errno == ERANGE {
                let nextSize = path.withCString { Darwin.listxattr($0, nil, 0, XATTR_NOFOLLOW) }
                if nextSize <= 0 { return [] }
                size = nextSize
                continue
            }
            throw FileOperationError.xattrFailed(path: path, name: "*", errno: errno)
        }
        throw FileOperationError.xattrFailed(path: path, name: "*", errno: ERANGE)
    }

    static func getXattr(at rawPath: String, name: String) throws -> Data {
        let path = canonicalVarPath(rawPath)
        var size = path.withCString { cPath in
            name.withCString { cName in
                Darwin.getxattr(cPath, cName, nil, 0, 0, XATTR_NOFOLLOW)
            }
        }
        if size < 0 {
            throw FileOperationError.xattrFailed(path: path, name: name, errno: errno)
        }
        if size == 0 { return Data() }

        for _ in 0..<4 {
            var data = Data(count: size)
            let got: ssize_t = data.withUnsafeMutableBytes { raw in
                path.withCString { cPath in
                    name.withCString { cName in
                        Darwin.getxattr(cPath, cName, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
                    }
                }
            }
            if got >= 0 {
                data.count = got
                return data
            }
            if errno == ERANGE {
                size = path.withCString { cPath in
                    name.withCString { cName in
                        Darwin.getxattr(cPath, cName, nil, 0, 0, XATTR_NOFOLLOW)
                    }
                }
                if size < 0 {
                    throw FileOperationError.xattrFailed(path: path, name: name, errno: errno)
                }
                continue
            }
            throw FileOperationError.xattrFailed(path: path, name: name, errno: errno)
        }
        throw FileOperationError.xattrFailed(path: path, name: name, errno: ERANGE)
    }

    static func setXattr(at rawPath: String, name: String, value: Data) throws {
        let path = canonicalVarPath(rawPath)
        let rc: Int32 = value.withUnsafeBytes { raw in
            path.withCString { cPath in
                name.withCString { cName in
                    Darwin.setxattr(cPath, cName, raw.baseAddress, value.count, 0, XATTR_NOFOLLOW)
                }
            }
        }
        if rc != 0 {
            throw FileOperationError.xattrFailed(path: path, name: name, errno: errno)
        }
    }

    static func removeXattr(at rawPath: String, name: String) throws {
        let path = canonicalVarPath(rawPath)
        let rc: Int32 = path.withCString { cPath in
            name.withCString { cName in
                Darwin.removexattr(cPath, cName, XATTR_NOFOLLOW)
            }
        }
        if rc != 0 {
            throw FileOperationError.xattrFailed(path: path, name: name, errno: errno)
        }
    }

    static func copyXattrs(from sourcePath: String, to destinationPath: String) {
        guard let names = try? listXattrNames(at: sourcePath) else { return }
        for name in names {
            if let data = try? getXattr(at: sourcePath, name: name) {
                try? setXattr(at: destinationPath, name: name, value: data)
            }
        }
    }

    /// Streams a regular file into a sibling temporary file, fsyncs, and installs it at `destinationPath`.
    /// When `allowReplace` is false, uses `RENAME_EXCL` so an existing file is never clobbered.
    static func copyRegularFileStaged(
        from rawSource: String,
        to rawDestination: String,
        allowReplace: Bool,
        preserveXattrs: Bool = true
    ) throws -> (sha256: String, bytes: Int64) {
        let source = canonicalVarPath(rawSource)
        let destination = canonicalVarPath(rawDestination)

        let (srcFD, srcErr) = openRegularNoFollow(at: source, flags: O_RDONLY)
        guard srcFD >= 0 else {
            throw mapErrno(srcErr, path: source)
        }
        defer { Darwin.close(srcFD) }

        guard let srcStat = fstatItem(fd: srcFD) else {
            throw mapErrno(errno, path: source)
        }

        if let dstStat = lstatItem(at: destination), sameObject(srcStat, dstStat) {
            throw FileOperationError.invalidPath("Source and destination refer to the same file: \(destination)")
        }

        let dstParent = parentPath(of: destination)
        let dstLeaf = lastPathComponent(of: destination)
        let (dirFD, dirErr) = openDirectoryNoFollow(at: dstParent)
        guard dirFD >= 0 else {
            throw mapErrno(dirErr, path: dstParent)
        }
        defer { Darwin.close(dirFD) }

        let tempName = ".osmium-stage-\(UUID().uuidString)"
        let tempPath = appendingComponent(tempName, to: dstParent)
        let mode: mode_t = (srcStat.st_mode & 0o777) | 0o600
        let (dstFD, dstErr) = openRegularNoFollow(at: tempPath, flags: O_WRONLY | O_CREAT | O_EXCL, mode: mode)
        guard dstFD >= 0 else {
            throw mapErrno(dstErr, path: tempPath)
        }

        var hasher = SHA256()
        var totalBytes: Int64 = 0
        var succeeded = false
        defer {
            Darwin.close(dstFD)
            if !succeeded {
                _ = tempPath.withCString { Darwin.unlink($0) }
            }
        }

        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: copyChunkSize)
        defer { buffer.deallocate() }

        while true {
            let n = readSome(fd: srcFD, buffer: buffer, maxLength: copyChunkSize)
            if n < 0 {
                throw mapErrno(errno, path: source)
            }
            if n == 0 { break }
            let writeErr = writeAll(fd: dstFD, bytes: buffer, count: n)
            if writeErr != 0 {
                throw mapErrno(writeErr, path: tempPath)
            }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            totalBytes += Int64(n)
        }

        if preserveXattrs {
            copyXattrs(from: source, to: tempPath)
        }

        // Restore exact rwx mode from source (if different from 0600-augmented)
        _ = Darwin.fchmod(dstFD, srcStat.st_mode & 0o777)
        let times = [
            timeval(tv_sec: srcStat.st_mtimespec.tv_sec, tv_usec: Int32(srcStat.st_mtimespec.tv_nsec / 1000)),
            timeval(tv_sec: srcStat.st_mtimespec.tv_sec, tv_usec: Int32(srcStat.st_mtimespec.tv_nsec / 1000))
        ]
        _ = times.withUnsafeBufferPointer { Darwin.futimes(dstFD, $0.baseAddress) }

        if Darwin.fsync(dstFD) != 0 {
            throw mapErrno(errno, path: tempPath)
        }

        let renameRC: Int32 = tempName.withCString { cTemp in
            dstLeaf.withCString { cDst in
                if allowReplace {
                    return Darwin.renameat(dirFD, cTemp, dirFD, cDst)
                } else {
                    return Darwin.renameatx_np(dirFD, cTemp, dirFD, cDst, UInt32(RENAME_EXCL))
                }
            }
        }
        if renameRC != 0 {
            throw mapErrno(errno, path: destination)
        }
        succeeded = true
        _ = syncDirectory(fd: dirFD)

        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digest, totalBytes)
    }

    static func sha256OfFile(at rawPath: String) throws -> (sha256: String, bytes: Int64) {
        let path = canonicalVarPath(rawPath)
        let (fd, err) = openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else {
            throw mapErrno(err, path: path)
        }
        defer { Darwin.close(fd) }

        var hasher = SHA256()
        var total: Int64 = 0
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: copyChunkSize)
        defer { buffer.deallocate() }

        while true {
            let n = readSome(fd: fd, buffer: buffer, maxLength: copyChunkSize)
            if n < 0 {
                throw mapErrno(errno, path: path)
            }
            if n == 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: n))
            total += Int64(n)
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (digest, total)
    }

    static func measureDirectoryTreeBytes(at rawDir: String) -> UInt64 {
        let dir = canonicalVarPath(rawDir)
        var total: UInt64 = 0
        var stack = [dir]
        while let current = stack.popLast() {
            guard let names = try? listDirectoryNames(at: current) else { continue }
            for name in names {
                let child = appendingComponent(name, to: current)
                guard let st = lstatItem(at: child) else { continue }
                if isRegularFile(st.st_mode) {
                    total &+= UInt64(max(0, st.st_size))
                } else if isDirectory(st.st_mode) {
                    stack.append(child)
                }
            }
        }
        return total
    }

    static func availableDiskBytes(at rawPath: String) -> UInt64? {
        let path = canonicalVarPath(rawPath)
        var fs = statfs()
        // Unqualified: `Darwin.statfs` resolves to `struct statfs`, not `statfs(2)`.
        let rc = path.withCString { statfs($0, &fs) }
        guard rc == 0 else { return nil }
        return UInt64(fs.f_bavail) &* UInt64(fs.f_bsize)
    }
}

// MARK: - SQLite Family Safety Helpers (adapted from WQAccess.m)

enum SQLiteFamilyHelper {
    static let companionSuffixes = ["-wal", "-shm", "-journal"]
    static let dataCompanionSuffixes = ["-wal", "-journal"]

    static func isCompanion(_ name: String) -> Bool {
        let lower = name.lowercased()
        for suffix in companionSuffixes {
            if lower.hasSuffix(suffix) && name.count > suffix.count {
                return true
            }
        }
        return false
    }

    static func baseName(for name: String) -> String {
        let lower = name.lowercased()
        for suffix in companionSuffixes {
            if lower.hasSuffix(suffix) && name.count > suffix.count {
                return String(name.dropLast(suffix.count))
            }
        }
        return name
    }

    static func companionSuffix(for name: String) -> String? {
        let lower = name.lowercased()
        for suffix in companionSuffixes {
            if lower.hasSuffix(suffix) && name.count > suffix.count {
                return String(name.suffix(suffix.count))
            }
        }
        return nil
    }

    /// Places every main database before its `-wal`/`-shm`/`-journal` companions.
    static func orderedIndices(for paths: [String]) -> [Int] {
        var result: [Int] = []
        result.reserveCapacity(paths.count)
        for isCompPass in [false, true] {
            for (idx, path) in paths.enumerated() {
                if isCompanion(POSIXFileHelpers.lastPathComponent(of: path)) == isCompPass {
                    result.append(idx)
                }
            }
        }
        return result
    }

    static func familyKey(for path: String) -> String {
        let canonical = POSIXFileHelpers.canonicalVarPath(path)
        let dir = POSIXFileHelpers.parentPath(of: canonical)
        let base = baseName(for: POSIXFileHelpers.lastPathComponent(of: canonical))
        return POSIXFileHelpers.appendingComponent(base, to: dir).lowercased()
    }

    /// True if a `-wal` or `-journal` holds uncommitted/uncheckpointed pages
    /// (non-empty and header is not zeroed out, matching `wq_sqlite_companion_holds_changes`).
    static func companionHoldsChanges(at rawPath: String, size: off_t) -> Bool {
        guard size > 0 else { return false }
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let (fd, _) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else { return true }
        defer { Darwin.close(fd) }

        let checkLen = min(Int(size), 32)
        var magic = [UInt8](repeating: 0, count: checkLen)
        let got = magic.withUnsafeMutableBufferPointer { buf in
            Darwin.pread(fd, buf.baseAddress, checkLen, 0)
        }
        guard got == checkLen else { return true }
        return magic.contains(where: { $0 != 0 })
    }

    static func isLockedByOtherProcess(at rawPath: String) -> Bool {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let (fd, _) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        // Unqualified: `Darwin.flock` resolves to `struct flock`, not `flock(2)`.
        return flock(fd, LOCK_EX | LOCK_NB) != 0 && errno == EWOULDBLOCK
    }

    static func lockedMember(for rawPath: String) -> String? {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let dir = POSIXFileHelpers.parentPath(of: path)
        let base = baseName(for: POSIXFileHelpers.lastPathComponent(of: path))
        var candidates = [base]
        for suffix in companionSuffixes {
            candidates.append(base + suffix)
        }
        for name in candidates {
            if isLockedByOtherProcess(at: POSIXFileHelpers.appendingComponent(name, to: dir)) {
                return name
            }
        }
        return nil
    }

    static func familyLockRefusal(for rawPath: String) -> String? {
        guard let locked = lockedMember(for: rawPath) else { return nil }
        let name = POSIXFileHelpers.lastPathComponent(of: rawPath)
        if locked == name {
            return "\(name) is currently locked by another process."
        }
        return "\(locked) belongs to the same SQLite database and is currently locked by another process."
    }

    static func pendingRefusal(for rawPath: String) -> String? {
        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let name = POSIXFileHelpers.lastPathComponent(of: path)
        if name.lowercased().hasSuffix("-shm") { return nil }
        let base = baseName(for: name)
        let dir = POSIXFileHelpers.parentPath(of: path)
        let dbPath = POSIXFileHelpers.appendingComponent(base, to: dir)
        guard let dbStat = POSIXFileHelpers.lstatItem(at: dbPath),
              POSIXFileHelpers.isRegularFile(dbStat.st_mode) else {
            return nil
        }
        for suffix in dataCompanionSuffixes {
            let companion = base + suffix
            let sidePath = POSIXFileHelpers.appendingComponent(companion, to: dir)
            if let sideStat = POSIXFileHelpers.lstatItem(at: sidePath),
               POSIXFileHelpers.isRegularFile(sideStat.st_mode),
               companionHoldsChanges(at: sidePath, size: sideStat.st_size) {
                return "\(companion) holds pending SQLite changes not yet checkpointed into \(base)."
            }
        }
        return nil
    }

    static func importRefusal(destinationPath rawDest: String, incomingLowercasedNames: Set<String>) -> String? {
        let dest = POSIXFileHelpers.canonicalVarPath(rawDest)
        let name = POSIXFileHelpers.lastPathComponent(of: dest)
        let dir = POSIXFileHelpers.parentPath(of: dest)
        let base = baseName(for: name)

        if isCompanion(name) {
            if incomingLowercasedNames.contains(base.lowercased()) {
                return nil
            }
            let dbPath = POSIXFileHelpers.appendingComponent(base, to: dir)
            if let dbStat = POSIXFileHelpers.lstatItem(at: dbPath),
               POSIXFileHelpers.isRegularFile(dbStat.st_mode) {
                return "\(name) cannot be placed alone beside existing SQLite database \(base)."
            }
            return nil
        }

        for suffix in dataCompanionSuffixes {
            let companion = base + suffix
            if incomingLowercasedNames.contains(companion.lowercased()) { continue }
            let sidePath = POSIXFileHelpers.appendingComponent(companion, to: dir)
            if let sideStat = POSIXFileHelpers.lstatItem(at: sidePath),
               POSIXFileHelpers.isRegularFile(sideStat.st_mode),
               companionHoldsChanges(at: sidePath, size: sideStat.st_size) {
                return "Destination \(companion) holds pending SQLite changes for \(base)."
            }
        }
        return nil
    }

    static func freeName(in rawDir: String, preferredName name: String, claimed: inout Set<String>) -> String? {
        let dir = POSIXFileHelpers.canonicalVarPath(rawDir)
        let ns = name as NSString
        let ext = ns.pathExtension
        var stem = ns.deletingPathExtension
        if stem.isEmpty {
            stem = name
        }
        for n in 1..<10_000 {
            let candidate: String
            if n == 1 {
                candidate = name
            } else if !ext.isEmpty && stem != name {
                candidate = "\(stem) \(n).\(ext)"
            } else {
                candidate = "\(stem) \(n)"
            }
            let lower = candidate.lowercased()
            if claimed.contains(lower) { continue }
            if POSIXFileHelpers.lstatItem(at: POSIXFileHelpers.appendingComponent(candidate, to: dir)) != nil {
                continue
            }
            claimed.insert(lower)
            return candidate
        }
        return nil
    }

    static func freeFamilyName(in rawDir: String, preferredName name: String, claimed: inout Set<String>) -> String? {
        let dir = POSIXFileHelpers.canonicalVarPath(rawDir)
        var tried = claimed
        for _ in 0..<10_000 {
            guard let candidate = freeName(in: dir, preferredName: name, claimed: &tried) else {
                return nil
            }
            var familyFree = true
            for suffix in companionSuffixes {
                let comp = candidate + suffix
                if claimed.contains(comp.lowercased()) ||
                    POSIXFileHelpers.lstatItem(at: POSIXFileHelpers.appendingComponent(comp, to: dir)) != nil {
                    familyFree = false
                    break
                }
            }
            if !familyFree { continue }
            claimed.insert(candidate.lowercased())
            for suffix in companionSuffixes {
                claimed.insert((candidate + suffix).lowercased())
            }
            return candidate
        }
        return nil
    }
}

// MARK: - Backup Stamp Generator & Chronological Ordering (adapted from WQAccessSafety.h)

enum BackupStamp {
    private static let state = OSAllocatedUnfairLock(initialState: (lastPrefix: "", counter: UInt64(0)))

    static func generate(date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMdd-HHmmss-SSS"
        let prefix = formatter.string(from: date)

        let seq: UInt64 = state.withLock { st in
            if st.lastPrefix == prefix {
                st.counter += 1
            } else {
                st.lastPrefix = prefix
                st.counter = 1
            }
            return st.counter
        }
        return "\(prefix)-\(seq)"
    }

    static func isValid(_ stamp: String) -> Bool {
        guard stamp.count >= 15 else { return false }
        let parts = stamp.split(separator: "-", omittingEmptySubsequences: false)
        guard (2...4).contains(parts.count) else { return false }
        guard parts[0].count == 8, parts[1].count == 6,
              parts[0].allSatisfy(\.isASCII), parts[0].allSatisfy(\.isNumber),
              parts[1].allSatisfy(\.isASCII), parts[1].allSatisfy(\.isNumber) else {
            return false
        }
        if parts.count >= 3 {
            guard parts[2].count == 3, parts[2].allSatisfy(\.isASCII), parts[2].allSatisfy(\.isNumber) else {
                return false
            }
        }
        if parts.count == 4 {
            guard let first = parts[3].first, first != "0",
                  parts[3].allSatisfy(\.isASCII), parts[3].allSatisfy(\.isNumber),
                  UInt64(parts[3]) != nil else {
                return false
            }
        }
        return parseDate(stamp) != nil
    }

    static func parseDate(_ stamp: String) -> Date? {
        guard stamp.count >= 15 else { return nil }
        let prefix = String(stamp.prefix(15))
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.isLenient = false
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        guard let date = formatter.date(from: prefix),
              formatter.string(from: date) == prefix else {
            return nil
        }
        return date
    }

    /// Chronological ordering: date, time, milliseconds, numeric counter ("-10" > "-9").
    static func compare(_ a: String, _ b: String) -> ComparisonResult {
        let validA = isValid(a)
        let validB = isValid(b)
        if !validA || !validB {
            if validA != validB {
                return validA ? .orderedAscending : .orderedDescending
            }
            return a.compare(b)
        }
        let pa = a.split(separator: "-")
        let pb = b.split(separator: "-")
        let count = max(pa.count, pb.count)
        for idx in 0..<count {
            if idx >= pa.count { return .orderedAscending }
            if idx >= pb.count { return .orderedDescending }
            let x = UInt64(pa[idx]) ?? 0
            let y = UInt64(pb[idx]) ?? 0
            if x != y {
                return x < y ? .orderedAscending : .orderedDescending
            }
        }
        return .orderedSame
    }
}

// MARK: - Composition Bridge with Osmium Transaction / Version / Blob Stores

struct PreparedFileTransaction: Sendable {
    let assetID: String
    let path: String
    var journal: WriteTransactionJournal?
    let backupVersionID: UUID?
    let backupBlobDigest: String?
}

enum FileTransactionBridge {
    static func assetID(for rawPath: String) -> String {
        "file:\(POSIXFileHelpers.canonicalVarPath(rawPath))"
    }

    static func withOptionalAssetLock<R: Sendable>(
        for rawPath: String,
        context: FileTransactionContext?,
        operation: @Sendable () async throws -> R
    ) async throws -> R {
        if let coordinator = context?.coordinator {
            return try await coordinator.withAssetLock(for: assetID(for: rawPath), operation: operation)
        }
        return try await operation()
    }

    /// Captures the pre-mutation state of `path` into Osmium's BlobStore, VersionStore, and JournalStore.
    static func prepareMutation(
        at rawPath: String,
        expectedAfterExisted: Bool,
        expectedAfterDigest: String? = nil,
        expectedAfterBytes: Int64 = 0,
        backupDirection: VersionDirection = .preWriteBackup,
        context: FileTransactionContext?
    ) async throws -> PreparedFileTransaction? {
        guard let context else { return nil }
        guard context.blobStore != nil || context.versionStore != nil || context.journalStore != nil else {
            return nil
        }

        let path = POSIXFileHelpers.canonicalVarPath(rawPath)
        let asset = assetID(for: path)

        var beforeExisted = false
        var beforeDigest: String?
        var beforeBytes: Int64 = 0
        var backupBlobDigest: String?

        if let st = POSIXFileHelpers.lstatItem(at: path), POSIXFileHelpers.isRegularFile(st.st_mode) {
            beforeExisted = true
            let data = try Data(contentsOf: URL(fileURLWithPath: path), options: .uncached)
            beforeBytes = Int64(data.count)
            beforeDigest = TextDiffEngine.sha256Hex(data)
            if let blobStore = context.blobStore {
                let blob = try await blobStore.store(data: data)
                backupBlobDigest = blob.digest
            } else {
                backupBlobDigest = beforeDigest
            }
        }

        var backupVersionID = UUID()
        if let versionStore = context.versionStore {
            let existing = try await versionStore.versions(for: asset)
            let manifest = VersionManifest(
                versionID: backupVersionID,
                assetID: asset,
                parentVersionID: existing.first?.id,
                direction: backupDirection,
                taskID: context.taskID,
                note: context.note,
                entries: [
                    VersionEntry(
                        relativePath: path,
                        existed: beforeExisted,
                        blobDigest: backupBlobDigest,
                        bytes: beforeBytes
                    )
                ]
            )
            let saved = try await versionStore.save(
                manifest: manifest,
                relativePath: path,
                pinned: existing.isEmpty
            )
            backupVersionID = saved.id
        }

        var journal: WriteTransactionJournal?
        if let journalStore = context.journalStore {
            let record = WriteTransactionJournal(
                taskID: context.taskID,
                assetID: asset,
                relativePath: path,
                phase: .prepared,
                beforeExisted: beforeExisted,
                beforeHash: beforeDigest,
                beforeBytes: beforeBytes,
                afterExisted: expectedAfterExisted,
                afterHash: expectedAfterDigest,
                afterBytes: expectedAfterBytes,
                backupVersionID: backupVersionID,
                backupBlobDigest: backupBlobDigest,
                targetBlobDigest: expectedAfterDigest
            )
            try await journalStore.save(record)
            journal = record
        }

        return PreparedFileTransaction(
            assetID: asset,
            path: path,
            journal: journal,
            backupVersionID: context.versionStore != nil ? backupVersionID : nil,
            backupBlobDigest: backupBlobDigest
        )
    }

    static func markWriting(
        _ prepared: inout PreparedFileTransaction?,
        context: FileTransactionContext?
    ) async {
        guard var current = prepared, var journal = current.journal, let journalStore = context?.journalStore else {
            return
        }
        journal.phase = .writing
        journal.updatedAt = Date()
        try? await journalStore.save(journal)
        current.journal = journal
        prepared = current
    }

    static func commitMutation(
        _ prepared: inout PreparedFileTransaction?,
        finalExisted: Bool,
        commitDirection: VersionDirection = .postWriteCommit,
        context: FileTransactionContext?
    ) async throws -> UUID? {
        guard var current = prepared, let context else { return nil }

        if var journal = current.journal, let journalStore = context.journalStore {
            journal.phase = .verifying
            journal.updatedAt = Date()
            try? await journalStore.save(journal)
            current.journal = journal
        }

        var afterDigest: String?
        var afterBytes: Int64 = 0
        if finalExisted,
           let st = POSIXFileHelpers.lstatItem(at: current.path),
           POSIXFileHelpers.isRegularFile(st.st_mode) {
            let data = try Data(contentsOf: URL(fileURLWithPath: current.path), options: .uncached)
            afterBytes = Int64(data.count)
            if let blobStore = context.blobStore {
                let blob = try await blobStore.store(data: data)
                afterDigest = blob.digest
            } else {
                afterDigest = TextDiffEngine.sha256Hex(data)
            }
        }

        var commitVersionID: UUID?
        if let versionStore = context.versionStore {
            let id = UUID()
            let manifest = VersionManifest(
                versionID: id,
                assetID: current.assetID,
                parentVersionID: current.backupVersionID,
                direction: commitDirection,
                taskID: context.taskID,
                note: context.note,
                entries: [
                    VersionEntry(
                        relativePath: current.path,
                        existed: finalExisted,
                        blobDigest: afterDigest,
                        bytes: afterBytes
                    )
                ]
            )
            let saved = try await versionStore.save(
                manifest: manifest,
                relativePath: current.path,
                pinned: false
            )
            commitVersionID = saved.id
        }

        if var journal = current.journal, let journalStore = context.journalStore {
            journal.phase = .completed
            journal.updatedAt = Date()
            try? await journalStore.save(journal)
            current.journal = journal
        }
        prepared = current
        return commitVersionID
    }

    static func markFailed(
        _ prepared: inout PreparedFileTransaction?,
        error: Error,
        needsManualResolution: Bool = false,
        context: FileTransactionContext?
    ) async {
        guard var current = prepared, var journal = current.journal, let journalStore = context?.journalStore else {
            return
        }
        journal.phase = .failed
        journal.needsManualResolution = needsManualResolution
        journal.errorMessage = error.localizedDescription
        journal.updatedAt = Date()
        try? await journalStore.save(journal)
        current.journal = journal
        prepared = current
    }
}
