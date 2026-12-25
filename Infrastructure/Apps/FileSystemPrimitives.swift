import CryptoKit
import Darwin
import Foundation

// MARK: - POSIX Stat Wrapper

public struct PosixStat: Sendable, Hashable {
    public let device: UInt64
    public let inode: UInt64
    public let mode: UInt32
    public let nlink: Int
    public let logicalSize: UInt64
    public let allocatedBytes: UInt64
    public let mtimeSec: Int64
    public let mtimeNsec: Int64
    public let ctimeSec: Int64
    public let ctimeNsec: Int64

    public var fileType: UInt32 { mode & UInt32(S_IFMT) }
    public var permissions: UInt32 { mode & 0o7777 }
    public var isRegular: Bool { fileType == UInt32(S_IFREG) }
    public var isDirectory: Bool { fileType == UInt32(S_IFDIR) }
    public var isSymlink: Bool { fileType == UInt32(S_IFLNK) }
    public var isUnsupportedSpecial: Bool {
        fileType == UInt32(S_IFSOCK)
            || fileType == UInt32(S_IFIFO)
            || fileType == UInt32(S_IFCHR)
            || fileType == UInt32(S_IFBLK)
    }

    public var identityKey: FileIdentityKey {
        FileIdentityKey(device: device, inode: inode)
    }

    init(_ st: Darwin.stat) {
        self.device = UInt64(UInt32(bitPattern: st.st_dev))
        self.inode = UInt64(st.st_ino)
        self.mode = UInt32(st.st_mode)
        self.nlink = Int(st.st_nlink)
        self.logicalSize = st.st_size > 0 ? UInt64(st.st_size) : 0
        self.allocatedBytes = st.st_blocks > 0 ? UInt64(st.st_blocks) * 512 : 0
        self.mtimeSec = Int64(st.st_mtimespec.tv_sec)
        self.mtimeNsec = Int64(st.st_mtimespec.tv_nsec)
        self.ctimeSec = Int64(st.st_ctimespec.tv_sec)
        self.ctimeNsec = Int64(st.st_ctimespec.tv_nsec)
    }

    public static func lstat(path: String) -> Result<PosixStat, AppEngineError> {
        var st = Darwin.stat()
        let rc = path.withCString { Darwin.lstat($0, &st) }
        if rc == 0 {
            return .success(PosixStat(st))
        }
        let code = errno
        return .failure(AppEngineError.posixFailed(operation: "lstat \(path)", code: code))
    }

    public static func fstatat(dirFD: Int32, name: String) -> Result<PosixStat, AppEngineError> {
        var st = Darwin.stat()
        let rc = name.withCString { Darwin.fstatat(dirFD, $0, &st, AT_SYMLINK_NOFOLLOW) }
        if rc == 0 {
            return .success(PosixStat(st))
        }
        let code = errno
        return .failure(AppEngineError.posixFailed(operation: "fstatat \(name) in directory fd \(dirFD)", code: code))
    }

    public static func fstat(fd: Int32) -> Result<PosixStat, AppEngineError> {
        var st = Darwin.stat()
        let rc = Darwin.fstat(fd, &st)
        if rc == 0 {
            return .success(PosixStat(st))
        }
        let code = errno
        return .failure(AppEngineError.posixFailed(operation: "fstat fd \(fd)", code: code))
    }
}

// MARK: - Path Safety & Identifier Validation (WQCacheSafety.h + WQAppsSupport.h)

public enum AppPathSafety {
    public static let containerMetadataFileName = ".com.apple.mobile_container_manager.metadata.plist"
    public static let containerMetadataStandInName = ".wq-container-metadata.plist"
    public static let groupBackupPartName = "Group"
    public static let builtInCacheRelatives: [String] = ["Library/Caches", "tmp"]
    private static let forbiddenCustomLibrarySubfolders: Set<String> = [
        "Preferences",
        "SyncedPreferences",
        "Cookies",
        "Saved Application State"
    ]
    private static let allowedCustomRoots: Set<String> = ["Library", "Documents", "tmp"]
    private static let validBundleIDAllowedChars = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_"
    )

    public static func isValidBundleID(_ bundleID: String) -> Bool {
        guard bundleID.count >= 3, bundleID.count <= 255 else { return false }
        if bundleID.hasPrefix(".") || bundleID.hasSuffix(".") || bundleID.contains("..") {
            return false
        }
        return bundleID.unicodeScalars.allSatisfy { validBundleIDAllowedChars.contains($0) }
    }

    public static func isGroupID(_ identifier: String) -> Bool {
        isValidBundleID(identifier) && identifier.hasPrefix("group.") && identifier.count > 6
    }

    public static func backupParts(for identifier: String) -> [String] {
        isGroupID(identifier) ? [groupBackupPartName] : ["Documents", "Library"]
    }

    /// 2 = names the app directly, 1 = same developer prefix (excluding com.apple), 0 = unrelated.
    public static func groupRelation(groupID: String, bundleID: String) -> Int {
        guard isGroupID(groupID), isValidBundleID(bundleID) else { return 0 }
        let group = String(groupID.dropFirst(6)).lowercased()
        let app = bundleID.lowercased()
        if group == app || group.hasPrefix(app + ".") || app.hasPrefix(group + ".") {
            return 2
        }
        let g = group.split(separator: ".").map(String.init)
        let a = app.split(separator: ".").map(String.init)
        guard g.count >= 2, a.count >= 2 else { return 0 }
        if g[0] != a[0] || g[1] != a[1] { return 0 }
        if g[0] == "com" && g[1] == "apple" { return 0 }
        return 1
    }

    /// Clean user-provided backup name: single line, <= 60 composed characters, no bidi reordering controls.
    public static func cleanBackupName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        var scalars: [UnicodeScalar] = []
        scalars.reserveCapacity(raw.unicodeScalars.count)
        var lastWasSpace = false
        for s in raw.unicodeScalars {
            let v = s.value
            // Strip bidi reordering controls (U+202A..202E, U+2066..2069).
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) {
                continue
            }
            // Replace control chars, line/paragraph separators with single space.
            if v < 0x20 || (v >= 0x7F && v <= 0x9F) || v == 0x2028 || v == 0x2029 {
                if !lastWasSpace {
                    scalars.append(UnicodeScalar(0x20)!)
                    lastWasSpace = true
                }
                continue
            }
            scalars.append(s)
            lastWasSpace = (v == 0x20)
        }
        let cleaned = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty else { return nil }
        let limited = String(cleaned.prefix(60)).trimmingCharacters(in: .whitespaces)
        return limited.isEmpty ? nil : limited
    }

    public static func canonicalPath(_ path: String) -> String {
        let standard = (path as NSString).standardizingPath
        var resolved = [CChar](repeating: 0, count: Int(PATH_MAX))
        if standard.withCString({ Darwin.realpath($0, &resolved) }) != nil {
            return String(cString: resolved)
        }
        let parent = (standard as NSString).deletingLastPathComponent
        let last = (standard as NSString).lastPathComponent
        if !parent.isEmpty, parent.withCString({ Darwin.realpath($0, &resolved) }) != nil {
            let resolvedParent = String(cString: resolved)
            if resolvedParent == "/" {
                return "/" + last
            }
            return resolvedParent + "/" + last
        }
        return standard
    }

    /// Checks every existing path component (and optionally allows a missing final component) without following symlinks.
    public static func hasNoSymlinkAncestry(_ path: String, allowMissingFinal: Bool) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty else { return false }
        let components = (path as NSString).pathComponents
        guard components.count >= 2, components.first == "/" else { return false }

        var prefix = "/"
        for index in 1..<components.count {
            let component = components[index]
            if component == "." || component == ".." || component == "/" {
                if component == "/" && index == components.count - 1 { continue }
                return false
            }
            prefix = prefix == "/" ? "/" + component : prefix + "/" + component
            switch PosixStat.lstat(path: prefix) {
            case .success(let st):
                if st.isSymlink { return false }
            case .failure(let err):
                if allowMissingFinal && index == components.count - 1 && err.posixErrno == ENOENT {
                    return true
                }
                return false
            }
        }
        return true
    }

    /// Checks lexical shape, no-follow ancestry, and canonical path agreement (WQCacheSafetyTargetMatchesContainer).
    public static func targetMatchesContainer(
        target: String,
        container: String,
        relativePath: String
    ) -> Bool {
        guard !relativePath.isEmpty, !relativePath.hasPrefix("/") else { return false }
        for component in (relativePath as NSString).pathComponents {
            if component == "." || component == ".." { return false }
        }
        let lexicalTarget = (target as NSString).standardizingPath
        let lexicalExpected = ((container as NSString).appendingPathComponent(relativePath) as NSString).standardizingPath
        guard lexicalTarget == lexicalExpected else { return false }

        // Resolve canonical container first so /var -> /private/var symlink on Apple platforms doesn't reject valid temp/container paths.
        let canonicalContainer = canonicalPath(container)
        let canonicalExpected = (canonicalContainer as NSString).appendingPathComponent(relativePath)
        let canonicalTarget = canonicalPath(target)
        guard canonicalTarget == canonicalExpected else { return false }

        guard hasNoSymlinkAncestry(canonicalContainer, allowMissingFinal: false) else { return false }
        guard hasNoSymlinkAncestry(canonicalTarget, allowMissingFinal: true) else { return false }
        return true
    }

    /// Validates a custom cache cleaner relative path (WQCacheCustomRelativeValid).
    public static func isValidCustomCacheRelativePath(_ relative: String) -> Bool {
        guard !relative.isEmpty, !relative.hasPrefix("/"), !relative.contains("\0") else { return false }
        let parts = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 2 else { return false }
        for part in parts {
            if part.isEmpty || part == "." || part == ".." { return false }
        }
        guard allowedCustomRoots.contains(parts[0]) else { return false }
        if parts[0] == "Library" && forbiddenCustomLibrarySubfolders.contains(parts[1]) {
            return false
        }
        return true
    }

    public static func relativePath(_ inner: String, isInside outer: String) -> Bool {
        inner == outer || inner.hasPrefix(outer + "/")
    }

    public static func customCacheOverlap(
        relative: String,
        others: [String]
    ) -> (overlappingPath: String, isBuiltIn: Bool)? {
        for folder in builtInCacheRelatives {
            if relativePath(relative, isInside: folder) {
                return (folder, true)
            }
        }
        for other in others {
            if relativePath(relative, isInside: other) || relativePath(other, isInside: relative) {
                return (other, false)
            }
        }
        return nil
    }

    public static func readExtendedAttribute(path: String, name: String) -> String? {
        let maxLen = 1024
        var buffer = [UInt8](repeating: 0, count: maxLen)
        let len = path.withCString { cPath in
            name.withCString { cName in
                Darwin.getxattr(cPath, cName, &buffer, maxLen, 0, XATTR_NOFOLLOW)
            }
        }
        guard len > 0 else { return nil }
        return String(bytes: buffer.prefix(len), encoding: .utf8)
    }

    public static func readSymlinkTarget(path: String) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let len = path.withCString { Darwin.readlink($0, &buffer, buffer.count - 1) }
        guard len >= 0, len < buffer.count else { return nil }
        buffer[len] = 0
        return String(cString: buffer)
    }

    /// Opens a directory component-by-component without following any symbolic links.
    public static func openDirectoryNoFollow(_ path: String) -> Int32 {
        let canonical = canonicalPath(path)
        guard hasNoSymlinkAncestry(canonical, allowMissingFinal: false) else {
            errno = ELOOP
            return -1
        }
        return canonical.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
    }
}

// MARK: - Durable File Persistence

public enum DurableFileWriter {
    public static func writeAtomically(_ data: Data, to destinationURL: URL) throws -> Bool {
        let fm = FileManager.default
        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            guard fm.createFile(atPath: tempURL.path, contents: nil) else {
                throw AppEngineError.ioFailed("Failed to create temp file \(tempURL.lastPathComponent)")
            }
            let handle = try FileHandle(forWritingTo: tempURL)
            do {
                try handle.write(contentsOf: data)
                try handle.synchronize()
                try handle.close()
            } catch {
                try? handle.close()
                throw error
            }

            let renameRC: Int32 = tempURL.withUnsafeFileSystemRepresentation { src in
                destinationURL.withUnsafeFileSystemRepresentation { dst in
                    guard let src, let dst else { return -1 }
                    return Darwin.rename(src, dst)
                }
            }
            guard renameRC == 0 else {
                let code = errno
                throw AppEngineError.ioFailed("Atomic rename failed (\(code)): \(String(cString: strerror(code)))")
            }

            // Sync parent directory to make rename durable.
            let dirFD = parentDir.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
            if dirFD >= 0 {
                _ = Darwin.fsync(dirFD)
                Darwin.close(dirFD)
            }
            return true
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }
}

// MARK: - Hard-Link Deduplicating Directory Walker

public struct TreeMeasurement: Sendable, Hashable {
    public let logicalBytes: UInt64
    public let allocatedBytes: UInt64
    public let fileCount: Int
    public let directoryCount: Int
    public let symlinkCount: Int
    public let hardLinkDuplicatesSkipped: Int
    public let inaccessibleCount: Int
    public let cancelled: Bool

    public static let empty = TreeMeasurement(
        logicalBytes: 0,
        allocatedBytes: 0,
        fileCount: 0,
        directoryCount: 0,
        symlinkCount: 0,
        hardLinkDuplicatesSkipped: 0,
        inaccessibleCount: 0,
        cancelled: false
    )
}

public enum HardLinkDeduplicatingWalker {
    public struct FileHit: Sendable, Hashable {
        public let path: String
        public let name: String
        public let logicalBytes: UInt64
        public let allocatedBytes: UInt64
    }

    public static func measureTree(
        at rootPath: String,
        seenIdentities: inout Set<FileIdentityKey>,
        cancellation: AppCancellationToken? = nil,
        collectFileHit: ((FileHit) -> Void)? = nil
    ) -> TreeMeasurement {
        if cancellation?.isCancelled == true {
            return TreeMeasurement(
                logicalBytes: 0,
                allocatedBytes: 0,
                fileCount: 0,
                directoryCount: 0,
                symlinkCount: 0,
                hardLinkDuplicatesSkipped: 0,
                inaccessibleCount: 0,
                cancelled: true
            )
        }

        switch PosixStat.lstat(path: rootPath) {
        case .failure(let err):
            if err.posixErrno == ENOENT || err.posixErrno == ENOTDIR {
                return .empty
            }
            return TreeMeasurement(
                logicalBytes: 0,
                allocatedBytes: 0,
                fileCount: 0,
                directoryCount: 0,
                symlinkCount: 0,
                hardLinkDuplicatesSkipped: 0,
                inaccessibleCount: 1,
                cancelled: false
            )
        case .success(let rootStat):
            if rootStat.isSymlink {
                return TreeMeasurement(
                    logicalBytes: 0,
                    allocatedBytes: 0,
                    fileCount: 0,
                    directoryCount: 0,
                    symlinkCount: 1,
                    hardLinkDuplicatesSkipped: 0,
                    inaccessibleCount: 0,
                    cancelled: false
                )
            }
            if rootStat.isRegular {
                let key = rootStat.identityKey
                if seenIdentities.contains(key) {
                    return TreeMeasurement(
                        logicalBytes: 0,
                        allocatedBytes: 0,
                        fileCount: 1,
                        directoryCount: 0,
                        symlinkCount: 0,
                        hardLinkDuplicatesSkipped: 1,
                        inaccessibleCount: 0,
                        cancelled: false
                    )
                }
                seenIdentities.insert(key)
                collectFileHit?(
                    FileHit(
                        path: rootPath,
                        name: (rootPath as NSString).lastPathComponent,
                        logicalBytes: rootStat.logicalSize,
                        allocatedBytes: rootStat.allocatedBytes
                    )
                )
                return TreeMeasurement(
                    logicalBytes: rootStat.logicalSize,
                    allocatedBytes: rootStat.allocatedBytes,
                    fileCount: 1,
                    directoryCount: 0,
                    symlinkCount: 0,
                    hardLinkDuplicatesSkipped: 0,
                    inaccessibleCount: 0,
                    cancelled: false
                )
            }
            guard rootStat.isDirectory else { return .empty }
        }

        var logicalBytes: UInt64 = 0
        var allocatedBytes: UInt64 = 0
        var fileCount = 0
        var directoryCount = 0
        var symlinkCount = 0
        var hardLinkDuplicatesSkipped = 0
        var inaccessibleCount = 0
        var checkedSteps = 0

        var pending: [String] = [rootPath]
        while let currentDir = pending.popLast() {
            if cancellation?.isCancelled == true {
                return TreeMeasurement(
                    logicalBytes: logicalBytes,
                    allocatedBytes: allocatedBytes,
                    fileCount: fileCount,
                    directoryCount: directoryCount,
                    symlinkCount: symlinkCount,
                    hardLinkDuplicatesSkipped: hardLinkDuplicatesSkipped,
                    inaccessibleCount: inaccessibleCount,
                    cancelled: true
                )
            }

            let fd = currentDir.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            if fd < 0 {
                if errno != ENOENT && errno != ENOTDIR {
                    inaccessibleCount += 1
                }
                continue
            }

            guard let stream = Darwin.fdopendir(fd) else {
                Darwin.close(fd)
                inaccessibleCount += 1
                continue
            }
            defer { Darwin.closedir(stream) }

            let dirFD = Darwin.dirfd(stream)
            while let entryPtr = Darwin.readdir(stream) {
                checkedSteps += 1
                if checkedSteps % 64 == 0, cancellation?.isCancelled == true {
                    return TreeMeasurement(
                        logicalBytes: logicalBytes,
                        allocatedBytes: allocatedBytes,
                        fileCount: fileCount,
                        directoryCount: directoryCount,
                        symlinkCount: symlinkCount,
                        hardLinkDuplicatesSkipped: hardLinkDuplicatesSkipped,
                        inaccessibleCount: inaccessibleCount,
                        cancelled: true
                    )
                }

                let name = direntName(entryPtr)
                if name == "." || name == ".." || name.isEmpty { continue }

                switch PosixStat.fstatat(dirFD: dirFD, name: name) {
                case .failure(let err):
                    if err.posixErrno != ENOENT {
                        inaccessibleCount += 1
                    }
                case .success(let st):
                    let childPath = currentDir == "/" ? "/" + name : currentDir + "/" + name
                    if st.isRegular {
                        fileCount += 1
                        let key = st.identityKey
                        if seenIdentities.contains(key) {
                            hardLinkDuplicatesSkipped += 1
                        } else {
                            seenIdentities.insert(key)
                            logicalBytes &+= st.logicalSize
                            allocatedBytes &+= st.allocatedBytes
                            collectFileHit?(
                                FileHit(
                                    path: childPath,
                                    name: name,
                                    logicalBytes: st.logicalSize,
                                    allocatedBytes: st.allocatedBytes
                                )
                            )
                        }
                    } else if st.isDirectory {
                        directoryCount += 1
                        pending.append(childPath)
                    } else if st.isSymlink {
                        symlinkCount += 1
                    }
                }
            }
        }

        return TreeMeasurement(
            logicalBytes: logicalBytes,
            allocatedBytes: allocatedBytes,
            fileCount: fileCount,
            directoryCount: directoryCount,
            symlinkCount: symlinkCount,
            hardLinkDuplicatesSkipped: hardLinkDuplicatesSkipped,
            inaccessibleCount: inaccessibleCount,
            cancelled: false
        )
    }

    public static func direntName(_ entryPtr: UnsafeMutablePointer<Darwin.dirent>) -> String {
        var copy = entryPtr.pointee
        return withUnsafePointer(to: &copy.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cstr in
                String(cString: cstr)
            }
        }
    }
}

// MARK: - Tree Signature & Diff Engine (WQAppsSupport.h)

public enum TreeSignatureEngine {
    public struct ContentSignatureResult: Sendable, Hashable {
        public let exists: Bool
        public let digest: String
        public let listing: [String: String]
    }

    public static func sortedRelativePaths(
        at rootPath: String,
        cancellation: AppCancellationToken? = nil
    ) throws -> [String] {
        var result: [String] = []
        var stack: [(dirPath: String, relPrefix: String)] = [(rootPath, "")]

        while let current = stack.popLast() {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            let fd = current.dirPath.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            if fd < 0 {
                let code = errno
                throw AppEngineError.ioFailed("Cannot open directory \(current.dirPath): \(String(cString: strerror(code)))")
            }
            guard let stream = Darwin.fdopendir(fd) else {
                Darwin.close(fd)
                throw AppEngineError.ioFailed("Cannot read directory \(current.dirPath)")
            }
            defer { Darwin.closedir(stream) }
            let dirFD = Darwin.dirfd(stream)

            while let entryPtr = Darwin.readdir(stream) {
                if result.count % 256 == 0, cancellation?.isCancelled == true {
                    throw AppEngineError.cancelled
                }
                let name = HardLinkDeduplicatingWalker.direntName(entryPtr)
                if name == "." || name == ".." || name.isEmpty { continue }
                let relative = current.relPrefix.isEmpty ? name : current.relPrefix + "/" + name
                if relative == AppPathSafety.containerMetadataFileName { continue }
                result.append(relative)

                if case .success(let st) = PosixStat.fstatat(dirFD: dirFD, name: name), st.isDirectory {
                    let childPath = (current.dirPath as NSString).appendingPathComponent(name)
                    stack.append((childPath, relative))
                }
            }
        }

        result.sort()
        return result
    }

    /// Deterministic SHA-256 over tree metadata (shape or identity), omitting special files and container metadata.
    public static func treeMetadataSignature(
        at rootPath: String,
        includeIdentity: Bool
    ) throws -> (exists: Bool, digest: String) {
        switch PosixStat.lstat(path: rootPath) {
        case .failure(let err):
            if err.posixErrno == ENOENT { return (false, "<missing>") }
            throw AppEngineError.ioFailed("Cannot inspect \(rootPath): \(String(cString: strerror(err.posixErrno)))")
        case .success(let st):
            guard st.isDirectory else {
                throw AppEngineError.ioFailed("\(rootPath) is not a directory")
            }
        }

        let relativePaths = try sortedRelativePaths(at: rootPath)
        var hasher = SHA256()
        let tag: UInt8 = includeIdentity ? 0x49 : 0x53 // 'I' or 'S'

        for relative in relativePaths {
            let itemPath = (rootPath as NSString).appendingPathComponent(relative)
            guard case .success(let st) = PosixStat.lstat(path: itemPath) else {
                throw AppEngineError.ioFailed("Cannot inspect \(relative)")
            }
            if st.isUnsupportedSpecial { continue }
            hasher.update(data: Data([tag]))
            hashBlob(&hasher, Data(relative.utf8))
            hashU64(&hasher, UInt64(st.fileType))
            hashU64(&hasher, UInt64(st.permissions))
            if includeIdentity {
                hashU64(&hasher, st.inode)
                hashU64(&hasher, st.logicalSize)
                hashU64(&hasher, UInt64(bitPattern: st.mtimeSec))
                hashU64(&hasher, UInt64(bitPattern: st.mtimeNsec))
                hashU64(&hasher, UInt64(bitPattern: st.ctimeSec))
                hashU64(&hasher, UInt64(bitPattern: st.ctimeNsec))
            } else if st.isRegular {
                hashU64(&hasher, st.logicalSize)
            } else if st.isSymlink {
                guard let target = AppPathSafety.readSymlinkTarget(path: itemPath) else {
                    throw AppEngineError.ioFailed("Cannot read symlink \(relative)")
                }
                hashBlob(&hasher, Data(target.utf8))
            }
        }

        return (true, hexDigest(hasher.finalize()))
    }

    /// Streaming content-level SHA-256 signature with optional per-item listing and TOCTOU file-change detection.
    public static func treeContentSignature(
        at rootPath: String,
        recordListing: Bool = true,
        cancellation: AppCancellationToken? = nil
    ) throws -> ContentSignatureResult {
        switch PosixStat.lstat(path: rootPath) {
        case .failure(let err):
            if err.posixErrno == ENOENT {
                return ContentSignatureResult(exists: false, digest: "<missing>", listing: [:])
            }
            throw AppEngineError.ioFailed("Cannot inspect \(rootPath): \(String(cString: strerror(err.posixErrno)))")
        case .success(let st):
            guard st.isDirectory else {
                throw AppEngineError.ioFailed("\(rootPath) is not a directory")
            }
        }

        let relativePaths = try sortedRelativePaths(at: rootPath, cancellation: cancellation)
        var treeHasher = SHA256()
        var listing: [String: String] = [:]
        var buffer = [UInt8](repeating: 0, count: 65536)

        for relative in relativePaths {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            let itemPath = (rootPath as NSString).appendingPathComponent(relative)
            guard case .success(let itemStat) = PosixStat.lstat(path: itemPath) else {
                throw AppEngineError.ioFailed("Cannot inspect \(relative)")
            }
            if itemStat.isUnsupportedSpecial { continue }

            // An optional inout hasher cannot be formed inside a ternary argument.
            var itemHasher: SHA256? = recordListing ? SHA256() : nil
            let tag = Data([0x43]) // 'C'
            updateBoth(&treeHasher, &itemHasher, tag)
            updateBothBlob(&treeHasher, &itemHasher, Data(relative.utf8))
            updateBothU64(&treeHasher, &itemHasher, UInt64(itemStat.fileType))
            updateBothU64(&treeHasher, &itemHasher, UInt64(itemStat.permissions))
            updateBothU64(&treeHasher, &itemHasher, itemStat.logicalSize)

            if itemStat.isRegular {
                let fd = itemPath.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
                guard fd >= 0 else {
                    throw AppEngineError.ioFailed("Cannot open \(relative)")
                }
                defer { Darwin.close(fd) }

                guard case .success(let afterOpen) = PosixStat.fstat(fd: fd),
                      afterOpen.isRegular,
                      afterOpen.device == itemStat.device,
                      afterOpen.inode == itemStat.inode else {
                    throw AppEngineError.sourceKeptChanging(relative)
                }

                var readChunks = 0
                while true {
                    readChunks += 1
                    if readChunks % 64 == 0, cancellation?.isCancelled == true {
                        throw AppEngineError.cancelled
                    }
                    let n = Darwin.read(fd, &buffer, buffer.count)
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw AppEngineError.ioFailed("Read error on \(relative)")
                    }
                    if n == 0 { break }
                    let slice = Data(buffer.prefix(n))
                    updateBoth(&treeHasher, &itemHasher, slice)
                }

                guard case .success(let finalStat) = PosixStat.fstat(fd: fd),
                      finalStat.logicalSize == itemStat.logicalSize,
                      finalStat.mtimeSec == itemStat.mtimeSec,
                      finalStat.mtimeNsec == itemStat.mtimeNsec,
                      finalStat.ctimeSec == itemStat.ctimeSec,
                      finalStat.ctimeNsec == itemStat.ctimeNsec else {
                    throw AppEngineError.sourceKeptChanging(relative)
                }
            } else if itemStat.isSymlink {
                guard let target = AppPathSafety.readSymlinkTarget(path: itemPath) else {
                    throw AppEngineError.ioFailed("Cannot read symlink \(relative)")
                }
                updateBothBlob(&treeHasher, &itemHasher, Data(target.utf8))
            }

            if recordListing, let itemHasher {
                let digest = itemHasher.finalize()
                listing[relative] = formatListingEntry(stat: itemStat, digest: digest)
            }
        }

        return ContentSignatureResult(
            exists: true,
            digest: hexDigest(treeHasher.finalize()),
            listing: listing
        )
    }

    public static func compareBackupListing(
        _ recorded: [String: String],
        withLiveTree livePath: String,
        cancellation: AppCancellationToken? = nil
    ) throws -> BackupDiffSummary {
        guard case .success(let rootStat) = PosixStat.lstat(path: livePath), rootStat.isDirectory else {
            return BackupDiffSummary(
                added: [],
                modified: [],
                removed: recorded.keys.sorted(),
                unreadable: []
            )
        }

        let livePaths = try sortedRelativePaths(at: livePath, cancellation: cancellation)
        var modified: [String] = []
        var addedInLive: [String] = []
        var unreadable: [String] = []
        var seenLive = Set<String>()

        for relative in livePaths {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            let itemPath = (livePath as NSString).appendingPathComponent(relative)
            guard case .success(let st) = PosixStat.lstat(path: itemPath) else { continue }
            guard st.isRegular || st.isDirectory || st.isSymlink else { continue }
            seenLive.insert(relative)

            guard let expected = recorded[relative] else {
                addedInLive.append(relative)
                continue
            }
            if st.isDirectory {
                if !expected.hasPrefix("d ") {
                    modified.append(relative)
                }
                continue
            }
            let kindChar = st.isRegular ? "f" : "l"
            let shapePrefix = "\(kindChar) \(st.logicalSize) "
            if !expected.hasPrefix(shapePrefix) {
                modified.append(relative)
                continue
            }
            if let current = computeItemListingEntry(rootPath: livePath, relative: relative, stat: st, cancellation: cancellation) {
                if current != expected {
                    modified.append(relative)
                }
            } else {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                unreadable.append(relative)
            }
        }

        let deletedInLive = recorded.keys.filter { !seenLive.contains($0) }.sorted()
        return BackupDiffSummary(
            added: deletedInLive,       // In backup only -> restore will add it back
            modified: modified.sorted(),
            removed: addedInLive.sorted(), // In live only -> exact restore would remove it
            unreadable: unreadable.sorted()
        )
    }

    private static func computeItemListingEntry(
        rootPath: String,
        relative: String,
        stat itemStat: PosixStat,
        cancellation: AppCancellationToken?
    ) -> String? {
        let itemPath = (rootPath as NSString).appendingPathComponent(relative)
        var hasher = SHA256()
        hasher.update(data: Data([0x43]))
        hashBlob(&hasher, Data(relative.utf8))
        hashU64(&hasher, UInt64(itemStat.fileType))
        hashU64(&hasher, UInt64(itemStat.permissions))
        hashU64(&hasher, itemStat.logicalSize)

        if itemStat.isRegular {
            let fd = itemPath.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }
            guard case .success(let after) = PosixStat.fstat(fd: fd),
                  after.isRegular,
                  after.device == itemStat.device,
                  after.inode == itemStat.inode else { return nil }
            var buffer = [UInt8](repeating: 0, count: 65536)
            var reads = 0
            while true {
                reads += 1
                if reads % 64 == 0, cancellation?.isCancelled == true { return nil }
                let n = Darwin.read(fd, &buffer, buffer.count)
                if n < 0 {
                    if errno == EINTR { continue }
                    return nil
                }
                if n == 0 { break }
                hasher.update(data: Data(buffer.prefix(n)))
            }
            guard case .success(let finalStat) = PosixStat.fstat(fd: fd),
                  finalStat.logicalSize == itemStat.logicalSize,
                  finalStat.mtimeSec == itemStat.mtimeSec,
                  finalStat.mtimeNsec == itemStat.mtimeNsec else { return nil }
        } else if itemStat.isSymlink {
            guard let target = AppPathSafety.readSymlinkTarget(path: itemPath) else { return nil }
            hashBlob(&hasher, Data(target.utf8))
        }

        return formatListingEntry(stat: itemStat, digest: hasher.finalize())
    }

    private static func formatListingEntry(stat: PosixStat, digest: SHA256.Digest) -> String {
        let kind: Character = stat.isRegular ? "f" : (stat.isDirectory ? "d" : (stat.isSymlink ? "l" : "o"))
        let prefix = digest.prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(kind) \(stat.logicalSize) \(prefix)"
    }

    private static func hashU64(_ hasher: inout SHA256, _ value: UInt64) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { hasher.update(bufferPointer: $0) }
    }

    private static func hashBlob(_ hasher: inout SHA256, _ data: Data) {
        hashU64(&hasher, UInt64(data.count))
        if !data.isEmpty {
            hasher.update(data: data)
        }
    }

    private static func updateBoth(_ a: inout SHA256, _ b: inout SHA256?, _ data: Data) {
        a.update(data: data)
        b?.update(data: data)
    }

    private static func updateBothU64(_ a: inout SHA256, _ b: inout SHA256?, _ value: UInt64) {
        hashU64(&a, value)
        if b != nil {
            hashU64(&b!, value)
        }
    }

    private static func updateBothBlob(_ a: inout SHA256, _ b: inout SHA256?, _ data: Data) {
        hashBlob(&a, data)
        if b != nil {
            hashBlob(&b!, data)
        }
    }

    public static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}

// MARK: - Safe Recursive Copy & Purge Primitives

public enum SafeTreeOperations {
    /// Copies directory contents from `sourcePath` to `destinationPath` without following symlinks and skipping special files/container metadata.
    public static func copyDirectoryContents(
        from sourcePath: String,
        to destinationPath: String,
        protectedTopLevel: Set<String> = [AppPathSafety.containerMetadataFileName],
        overwriteExisting: Bool = true
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(atPath: destinationPath, withIntermediateDirectories: true)

        let relativePaths = try TreeSignatureEngine.sortedRelativePaths(at: sourcePath)
        for relative in relativePaths {
            let first = relative.split(separator: "/").first.map(String.init) ?? relative
            if protectedTopLevel.contains(first) { continue }

            let srcItem = (sourcePath as NSString).appendingPathComponent(relative)
            let dstItem = (destinationPath as NSString).appendingPathComponent(relative)
            guard case .success(let st) = PosixStat.lstat(path: srcItem) else {
                throw AppEngineError.ioFailed("Cannot inspect source item \(relative)")
            }
            if st.isUnsupportedSpecial { continue }

            if st.isDirectory {
                try fm.createDirectory(atPath: dstItem, withIntermediateDirectories: true)
                _ = dstItem.withCString { Darwin.chmod($0, mode_t((st.permissions & 0o777) | 0o700)) }
            } else if st.isRegular {
                let parent = (dstItem as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if fm.fileExists(atPath: dstItem) {
                    if !overwriteExisting { continue }
                    try fm.removeItem(atPath: dstItem)
                }
                let data = try Data(contentsOf: URL(fileURLWithPath: srcItem), options: .uncached)
                try data.write(to: URL(fileURLWithPath: dstItem), options: .atomic)
                _ = dstItem.withCString { Darwin.chmod($0, mode_t((st.permissions & 0o777) | 0o600)) }
            } else if st.isSymlink {
                guard let linkTarget = AppPathSafety.readSymlinkTarget(path: srcItem) else { continue }
                let parent = (dstItem as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                if case .success = PosixStat.lstat(path: dstItem) {
                    if !overwriteExisting { continue }
                    _ = dstItem.withCString { Darwin.unlink($0) }
                }
                let rc = linkTarget.withCString { targetC in
                    dstItem.withCString { dstC in
                        Darwin.symlink(targetC, dstC)
                    }
                }
                if rc != 0 {
                    throw AppEngineError.ioFailed("Failed to copy symlink \(relative)")
                }
            }
        }
    }

    public struct PurgeOutcome: Sendable, Hashable {
        public let deletedLogicalBytes: UInt64
        public let deletedAllocatedBytes: UInt64
        public let deletedItems: Int
        public let failedPaths: [String]
        public let cancelled: Bool
        /// Items kept because they were modified after the scan cutoff.
        public var skippedNewerItems: Int = 0
    }

    /// Empties all contents inside `directoryPath` (keeping the directory itself and any `protectedTopLevel` names) without following symlinks.
    public static func purgeDirectoryContents(
        at directoryPath: String,
        expectedDevice: UInt64? = nil,
        expectedInode: UInt64? = nil,
        protectedTopLevel: Set<String> = [AppPathSafety.containerMetadataFileName],
        cancellation: AppCancellationToken? = nil,
        skipModifiedAfter: Date? = nil
    ) throws -> PurgeOutcome {
        let canonical = AppPathSafety.canonicalPath(directoryPath)
        guard AppPathSafety.hasNoSymlinkAncestry(canonical, allowMissingFinal: false) else {
            throw AppEngineError.protectedSystemPath(directoryPath)
        }
        let rootFD = canonical.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        if rootFD < 0 {
            let code = errno
            if code == ENOENT {
                return PurgeOutcome(deletedLogicalBytes: 0, deletedAllocatedBytes: 0, deletedItems: 0, failedPaths: [], cancelled: false)
            }
            throw AppEngineError.ioFailed("Cannot open directory \(directoryPath) for purge: \(String(cString: strerror(code)))")
        }

        if let expectedDevice, let expectedInode {
            guard case .success(let st) = PosixStat.fstat(fd: rootFD),
                  st.isDirectory,
                  st.device == expectedDevice,
                  st.inode == expectedInode else {
                Darwin.close(rootFD)
                throw AppEngineError.targetChangedSinceScan(directoryPath)
            }
        }

        var deletedLogical: UInt64 = 0
        var deletedAllocated: UInt64 = 0
        var deletedCount = 0
        var failedPaths: [String] = []
        var seenIdentities = Set<FileIdentityKey>()
        var wasCancelled = false
        var skippedNewer = 0

        purgeOpenDirectory(
            fd: rootFD,
            displayPath: canonical,
            protectedNames: protectedTopLevel,
            seenIdentities: &seenIdentities,
            deletedLogical: &deletedLogical,
            deletedAllocated: &deletedAllocated,
            deletedCount: &deletedCount,
            failedPaths: &failedPaths,
            cancellation: cancellation,
            wasCancelled: &wasCancelled,
            skipModifiedAfter: skipModifiedAfter,
            skippedNewer: &skippedNewer
        )

        return PurgeOutcome(
            deletedLogicalBytes: deletedLogical,
            deletedAllocatedBytes: deletedAllocated,
            deletedItems: deletedCount,
            failedPaths: failedPaths,
            cancelled: wasCancelled,
            skippedNewerItems: skippedNewer
        )
    }

    private static func purgeOpenDirectory(
        fd: Int32,
        displayPath: String,
        protectedNames: Set<String>,
        seenIdentities: inout Set<FileIdentityKey>,
        deletedLogical: inout UInt64,
        deletedAllocated: inout UInt64,
        deletedCount: inout Int,
        failedPaths: inout [String],
        cancellation: AppCancellationToken?,
        wasCancelled: inout Bool,
        skipModifiedAfter: Date? = nil,
        skippedNewer: inout Int
    ) {
        guard let stream = Darwin.fdopendir(fd) else {
            Darwin.close(fd)
            failedPaths.append(displayPath)
            return
        }
        defer { Darwin.closedir(stream) }
        let dirFD = Darwin.dirfd(stream)

        var names: [String] = []
        while let entryPtr = Darwin.readdir(stream) {
            let name = HardLinkDeduplicatingWalker.direntName(entryPtr)
            if name == "." || name == ".." || name.isEmpty { continue }
            if protectedNames.contains(name) { continue }
            names.append(name)
        }

        for name in names {
            if cancellation?.isCancelled == true {
                wasCancelled = true
                return
            }
            let childPath = displayPath + "/" + name
            switch PosixStat.fstatat(dirFD: dirFD, name: name) {
            case .failure(let err):
                if err.posixErrno != ENOENT {
                    failedPaths.append(childPath)
                }
            case .success(let st):
                let modifiedAfterCutoff = skipModifiedAfter.map { cutoff in
                    Double(st.mtimeSec) + Double(st.mtimeNsec) / 1e9
                        > cutoff.timeIntervalSince1970
                } ?? false
                if !st.isDirectory, modifiedAfterCutoff {
                    // Created/modified after the scan: not part of what
                    // the user reviewed, keep it.
                    skippedNewer += 1
                    continue
                }
                if st.isDirectory {
                    let childFD = name.withCString { Darwin.openat(dirFD, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                    if childFD < 0 {
                        if errno != ENOENT {
                            failedPaths.append(childPath)
                        }
                        continue
                    }
                    let skippedBefore = skippedNewer
                    purgeOpenDirectory(
                        fd: childFD,
                        displayPath: childPath,
                        protectedNames: [],
                        seenIdentities: &seenIdentities,
                        deletedLogical: &deletedLogical,
                        deletedAllocated: &deletedAllocated,
                        deletedCount: &deletedCount,
                        failedPaths: &failedPaths,
                        cancellation: cancellation,
                        wasCancelled: &wasCancelled,
                        skipModifiedAfter: skipModifiedAfter,
                        skippedNewer: &skippedNewer
                    )
                    if wasCancelled { return }
                    if modifiedAfterCutoff || skippedNewer > skippedBefore {
                        // Directory itself or something inside it is newer
                        // than the scan; keep the directory.
                        if modifiedAfterCutoff { skippedNewer += 1 }
                        continue
                    }
                    let rc = name.withCString { Darwin.unlinkat(dirFD, $0, AT_REMOVEDIR) }
                    if rc == 0 {
                        deletedCount += 1
                    } else if errno != ENOENT {
                        failedPaths.append(childPath)
                    }
                } else {
                    let rc = name.withCString { Darwin.unlinkat(dirFD, $0, 0) }
                    if rc == 0 {
                        deletedCount += 1
                        if st.isRegular {
                            let key = st.identityKey
                            if !seenIdentities.contains(key) {
                                seenIdentities.insert(key)
                                deletedLogical &+= st.logicalSize
                                deletedAllocated &+= st.allocatedBytes
                            }
                        }
                    } else if errno != ENOENT {
                        failedPaths.append(childPath)
                    }
                }
            }
        }
    }
}
