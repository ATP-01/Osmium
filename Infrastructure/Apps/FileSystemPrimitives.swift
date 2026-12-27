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

    /// Shared container-identity parser (0.3.7 audit G3/A7):
    /// every identity source — metadata plist file,
    /// com.apple.containermanager.identity xattr, legacy
    /// .identifier xattr — funnels through here so the shapes
    /// cannot drift apart again. Accepts a plist blob with
    /// MCMMetadataIdentifier, multiline text with an
    /// `identifier:` line, or a plain identifier; trailing NUL
    /// padding is stripped and every candidate must pass
    /// isValidBundleID (a binary plist read as text used to
    /// yield "bplist00..." garbage identities).
    /// Both containermanager identity xattr spellings, shared
    /// by every Swift reader so they cannot drift (audit R2;
    /// the ObjC resolver mirrors this list).
    public static let containerIdentityXattrNames = [
        "com.apple.containermanager.identity",
        "com.apple.containermanager.identifier"
    ]

    public static func containerIdentity(from data: Data) -> String? {
        // A container identity always contains a dot
        // (com.example.app / group.com.example); a dotless
        // token is truncated garbage, not an identity.
        func valid(_ candidate: String) -> Bool {
            isValidBundleID(candidate) && candidate.contains(".")
        }
        if let plist = try? PropertyListSerialization
                .propertyList(from: data, format: nil)
                as? [String: Any] {
            // A parsed plist without a valid identifier is a
            // verdict, not an invitation to text-parse its
            // bytes (audit R2).
            guard let identifier =
                    plist["MCMMetadataIdentifier"] as? String,
                  valid(identifier)
            else { return nil }
            return identifier
        }
        // Binary-plist magic that failed to parse is garbage,
        // never a plain-text identity.
        if data.starts(with: Data("bplist00".utf8)) {
            return nil
        }
        var bytes = [UInt8](data)
        while bytes.last == 0 { bytes.removeLast() }
        guard let text = String(bytes: bytes, encoding: .utf8)
        else { return nil }
        for line in text.components(separatedBy: .newlines) {
            // whitespacesAndNewlines: CRLF leaves a trailing
            // \r that .whitespaces does not trim (audit R2).
            let candidate = line.trimmingCharacters(
                in: .whitespacesAndNewlines)
            if candidate.hasPrefix("identifier:") {
                let identifier = candidate
                    .dropFirst("identifier:".count)
                    .trimmingCharacters(
                        in: .whitespacesAndNewlines)
                if valid(identifier) {
                    return identifier
                }
            }
        }
        let plain = text.trimmingCharacters(
            in: .whitespacesAndNewlines)
        return valid(plain) ? plain : nil
    }

    public static func isGroupID(_ identifier: String) -> Bool {
        // Case-folded prefix (stage 38): bundle/group IDs are
        // case-insensitive in practice (stage 30/31/37), so a
        // "GROUP.com.example" Shortcuts/backup identifier is
        // the same group, not an app. The exact-prefix check
        // silently reclassified it everywhere isGroupID gates
        // (intent group lookup, groupRelation, backup parts).
        isValidBundleID(identifier)
            && identifier.lowercased().hasPrefix("group.")
            && identifier.count > 6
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
        // Resolve the longest existing ancestor, not just
        // the parent: a staged destination whose
        // intermediate directories do not exist yet
        // (data/Documents/file.txt before Documents is
        // created) kept its unresolved spelling while the
        // allowed root resolved fully, so the prefix check
        // rejected a legitimate in-root destination.
        var ancestor = standard
        var suffix: [String] = []
        while ancestor != "/" {
            let parent = (ancestor as NSString)
                .deletingLastPathComponent
            guard !parent.isEmpty else { break }
            suffix.insert(
                (ancestor as NSString).lastPathComponent,
                at: 0)
            ancestor = parent
            if ancestor.withCString({
                Darwin.realpath($0, &resolved)
            }) != nil {
                let resolvedAncestor = String(cString: resolved)
                let tail = suffix.joined(separator: "/")
                return resolvedAncestor == "/"
                    ? "/" + tail
                    : resolvedAncestor + "/" + tail
            }
        }
        // Stage 33: realpath can fail under a consumed extension
        // (or for a missing parent), but /var is always
        // /private/var on Apple platforms. Without the lexical
        // fallback the same container kept two spellings — and
        // two instance/entry IDs — depending on which scan route
        // enumerated it, so a merged rescan across routes kept
        // the stale row beside its replacement (stage 32 fixed
        // only the entry-ID suffix, not the instance ID).
        if standard == "/var" {
            return "/private/var"
        }
        if standard.hasPrefix("/var/") {
            return "/private" + standard
        }
        return standard
    }

    /// Bounded plist-dictionary read for container metadata and
    /// bundle Info plists. `NSDictionary(contentsOfFile:)` loads
    /// the whole file: a planted multi-GB metadata plist in
    /// another app's container was read into memory whole by
    /// the plain-path resolver (the FD enumeration already caps
    /// at 1 MiB, stage 29). O_NONBLOCK + O_NOFOLLOW + fstat:
    /// a fifo/symlink swapped in for the plist neither blocks
    /// the open nor redirects the read, and the cap is enforced
    /// on bytes actually read, not on a preceding stat.
    public static func readPlistDictionary(
        atPath path: String, maxBytes: Int = 1_048_576
    ) -> [String: Any]? {
        guard maxBytes > 0 else { return nil }
        let fd = path.withCString {
            Darwin.open(
                $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        guard case .success(let st) = PosixStat.fstat(fd: fd),
              st.isRegular
        else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while data.count <= maxBytes {
            let count = buffer.withUnsafeMutableBytes {
                Darwin.read(
                    fd, $0.baseAddress,
                    min($0.count, maxBytes + 1 - data.count))
            }
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            data.append(contentsOf: buffer.prefix(count))
        }
        guard !data.isEmpty, data.count <= maxBytes,
              let plist = try? PropertyListSerialization
                  .propertyList(from: data, format: nil)
                  as? [String: Any]
        else { return nil }
        return plist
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

    /// Like `hasNoSymlinkAncestry(allowMissingFinal: true)`
    /// but the whole not-yet-created suffix may be missing,
    /// not just the final component: extracting
    /// `Documents/file.txt` into a fresh staging root
    /// verifies the destination before `Documents` exists,
    /// and the strict check rejected every such file as
    /// unsafe. Only existing components are judged — a
    /// symlink among them still fails, and ENOTDIR (an
    /// ancestor is a regular file) still fails; ENOENT
    /// proves the remaining suffix does not exist yet.
    /// Callers must re-verify after creating the
    /// intermediate directories, before writing.
    public static func hasNoSymlinkInExistingAncestry(
        _ path: String
    ) -> Bool {
        guard path.hasPrefix("/"), !path.isEmpty else {
            return false
        }
        let components = (path as NSString).pathComponents
        guard components.count >= 2,
              components.first == "/" else { return false }
        var prefix = "/"
        for index in 1..<components.count {
            let component = components[index]
            if component == "." || component == ".."
                || component == "/" {
                if component == "/"
                    && index == components.count - 1 {
                    continue
                }
                return false
            }
            prefix = prefix == "/"
                ? "/" + component
                : prefix + "/" + component
            switch PosixStat.lstat(path: prefix) {
            case .success(let st):
                if st.isSymlink { return false }
            case .failure(let err):
                return err.posixErrno == ENOENT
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
        // APFS on iOS is case-insensitive: "Library/preferences"
        // resolves to the forbidden Preferences directory, so the
        // forbidden check must not key off exact spelling.
        if parts[0].lowercased() == "library"
            && forbiddenCustomLibrarySubfolders.contains(
                where: { $0.lowercased() == parts[1].lowercased() }) {
            return false
        }
        guard allowedCustomRoots.contains(parts[0]) else { return false }
        return true
    }

    public static func relativePath(_ inner: String, isInside outer: String) -> Bool {
        // Case-insensitive for the same reason: a case-variant
        // spelling of a built-in/other custom target is the same
        // directory on APFS, not a distinct uncovered target.
        let inner = inner.lowercased()
        let outer = outer.lowercased()
        return inner == outer || inner.hasPrefix(outer + "/")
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
        guard let data = readExtendedAttributeData(path: path, name: name)
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// Raw xattr bytes, bounded: the container-manager identity
    /// attribute is a plist blob, not a plain string (0.3.7).
    public static func readExtendedAttributeData(
        path: String, name: String, maxLen: Int = 65_536
    ) -> Data? {
        // Probe the length first (audit G8): no 64KB prealloc
        // per container, and an over-cap attribute is refused
        // before allocating for it.
        guard maxLen > 0 else { return nil }
        let probed = path.withCString { cPath in
            name.withCString { cName in
                Darwin.getxattr(cPath, cName, nil, 0, 0, XATTR_NOFOLLOW)
            }
        }
        guard probed > 0, probed <= maxLen else { return nil }
        var buffer = [UInt8](repeating: 0, count: probed)
        let len = path.withCString { cPath in
            name.withCString { cName in
                Darwin.getxattr(
                    cPath, cName, &buffer, probed, 0, XATTR_NOFOLLOW)
            }
        }
        // Grew between probe and read: refuse rather than
        // return a truncated attribute.
        guard len == probed else { return nil }
        return Data(buffer)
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
                // ENOTDIR here means the name was swapped for a
                // non-directory after fstatat listed it as one:
                // present but unmeasured, never known-complete
                // (stage 20). Only ENOENT (vanished) is benign.
                if errno != ENOENT {
                    inaccessibleCount += 1
                }
                continue
            }

            guard let stream = Darwin.fdopendir(fd) else {
                Darwin.close(fd)
                inaccessibleCount += 1
                continue
            }
            // No `defer` here (stage 25): inside the pending loop
            // it runs at function exit, so every visited
            // directory held its descriptor until the whole
            // measure returned — a wide cache tree hit EMFILE
            // and the rest read inaccessible. Close explicitly
            // on the cancellation return and after the listing.

            let dirFD = Darwin.dirfd(stream)
            // errno distinguishes EOF from a partial listing:
            // clear it before every readdir (end of the loop
            // body below, after fstatat may have set it), or a
            // mid-listing failure reads as a complete measure
            // and the scan/remaining size reports a fake zero.
            errno = 0
            while let entryPtr = Darwin.readdir(stream) {
                checkedSteps += 1
                if checkedSteps % 64 == 0, cancellation?.isCancelled == true {
                    Darwin.closedir(stream)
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
                if name == "." || name == ".." || name.isEmpty {
                    errno = 0
                    continue
                }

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
                errno = 0
            }
            if errno != 0 {
                // Partial listing: unseen entries were not
                // measured, so this tree is not known-complete.
                inaccessibleCount += 1
            }
            Darwin.closedir(stream)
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
            // No `defer` in the stack loop (stage 25): it runs
            // at function exit, holding every visited
            // directory's descriptor until the listing returns
            // — EMFILE on wide trees, after which open failures
            // masqueraded as unreadable subtrees. The do/catch
            // closes this stream on every throw below.
            do {
                let dirFD = Darwin.dirfd(stream)
                // errno distinguishes EOF from a partial
                // listing (same discipline as measureTree): a
                // mid-listing failure must not return a
                // truncated path list as complete — backup
                // signatures/diffs built on it would verify a
                // tree that was never fully seen.
                errno = 0
                while let entryPtr = Darwin.readdir(stream) {
                    if result.count % 256 == 0, cancellation?.isCancelled == true {
                        throw AppEngineError.cancelled
                    }
                    let name = HardLinkDeduplicatingWalker.direntName(entryPtr)
                    if name == "." || name == ".." || name.isEmpty {
                        errno = 0
                        continue
                    }
                    let relative = current.relPrefix.isEmpty ? name : current.relPrefix + "/" + name
                    // Case-folded (stage 37): APFS is
                    // case-insensitive, so a case-variant
                    // metadata name is the same protected file,
                    // not a signable/copyable cache item.
                    if relative.lowercased()
                        == AppPathSafety.containerMetadataFileName
                            .lowercased() {
                        errno = 0
                        continue
                    }
                    result.append(relative)

                    switch PosixStat.fstatat(dirFD: dirFD, name: name) {
                    case .success(let st) where st.isDirectory:
                        let childPath = (current.dirPath as NSString).appendingPathComponent(name)
                        stack.append((childPath, relative))
                    case .success:
                        break
                    case .failure(let err) where err.posixErrno == ENOENT:
                        // Vanished between readdir and fstatat:
                        // the name stays listed and the caller's
                        // own lstat reports it honestly.
                        break
                    case .failure(let err):
                        // Unstatable entry: whether it is a
                        // directory subtree is unknown, so the
                        // listing is not known-complete.
                        throw AppEngineError.ioFailed(
                            "Cannot inspect \(relative): \(String(cString: strerror(err.posixErrno)))")
                    }
                    errno = 0
                }
                if errno != 0 {
                    let code = errno
                    throw AppEngineError.ioFailed(
                        "Cannot read directory \(current.dirPath): \(String(cString: strerror(code)))")
                }
            } catch {
                Darwin.closedir(stream)
                throw error
            }
            Darwin.closedir(stream)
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
                // O_NONBLOCK (stage 26): a fifo swapped in after
                // the lstat must not block this open forever —
                // cancellation cannot interrupt a blocking open.
                // The fstat below still proves regular + inode.
                let fd = itemPath.withCString {
                    Darwin.open(
                        $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                            | O_CLOEXEC)
                }
                guard fd >= 0 else {
                    throw AppEngineError.ioFailed("Cannot open \(relative)")
                }
                // No `defer` in the per-file loop (stage 25):
                // it runs at function exit, holding every hashed
                // file's descriptor until the signature returns
                // — EMFILE on trees with many files. Close
                // explicitly on throw and on success below.
                do {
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
                } catch {
                    Darwin.close(fd)
                    throw error
                }
                Darwin.close(fd)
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
        // Case-folded (stage 46): APFS is case-insensitive,
        // so a live "preferences/a.plist" is the recorded
        // "Preferences/a.plist", not a backup-only item plus
        // a live extra. A recorded listing with two keys
        // folding to one name is ambiguous, never a match.
        // Keep the recorded spelling beside the value: the
        // per-item digest hashes the relative path, so a live
        // "preferences/a.plist" must be hashed under the
        // recorded "Preferences/a.plist" spelling or every
        // case-variant restore reads modified (stage 47).
        var recordedByFolded: [String: (key: String, value: String)] = [:]
        var ambiguousFolded = Set<String>()
        for (key, value) in recorded {
            let folded = key.lowercased()
            if recordedByFolded[folded] != nil {
                ambiguousFolded.insert(folded)
            } else {
                recordedByFolded[folded] = (key, value)
            }
        }

        for relative in livePaths {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            let itemPath = (livePath as NSString).appendingPathComponent(relative)
            // Stage 45: an unstatable live item is
            // unreadable, not absent — continuing counted
            // a recorded item as backup-only and hid a
            // live extra from the exact-restore verdict.
            // A special file is a live extra like any
            // other when the backup does not record it.
            let folded = relative.lowercased()
            guard case .success(let st) = PosixStat.lstat(path: itemPath) else {
                seenLive.insert(folded)
                unreadable.append(relative)
                continue
            }
            seenLive.insert(folded)
            if ambiguousFolded.contains(folded) {
                unreadable.append(relative)
                continue
            }
            guard st.isRegular || st.isDirectory || st.isSymlink else {
                if recordedByFolded[folded] == nil {
                    addedInLive.append(relative)
                } else {
                    modified.append(relative)
                }
                continue
            }

            guard let recordedEntry = recordedByFolded[folded] else {
                addedInLive.append(relative)
                continue
            }
            let expected = recordedEntry.value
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
            if let current = computeItemListingEntry(
                rootPath: livePath, relative: relative,
                recordedRelative: recordedEntry.key,
                stat: st, cancellation: cancellation) {
                if current != expected {
                    modified.append(relative)
                }
            } else {
                if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
                unreadable.append(relative)
            }
        }

        let deletedInLive = recorded.keys.filter {
            !seenLive.contains($0.lowercased())
        }.sorted()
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
        recordedRelative: String,
        stat itemStat: PosixStat,
        cancellation: AppCancellationToken?
    ) -> String? {
        let itemPath = (rootPath as NSString).appendingPathComponent(relative)
        var hasher = SHA256()
        hasher.update(data: Data([0x43]))
        // Hash the recorded spelling (stage 47, see
        // compareBackupListing): the digest was recorded
        // under that spelling, and APFS case variants are
        // the same file.
        hashBlob(&hasher, Data(recordedRelative.utf8))
        hashU64(&hasher, UInt64(itemStat.fileType))
        hashU64(&hasher, UInt64(itemStat.permissions))
        hashU64(&hasher, itemStat.logicalSize)

        if itemStat.isRegular {
            // O_NONBLOCK: same fifo-swap hang guard as
            // treeContentSignature (stage 26).
            let fd = itemPath.withCString {
                Darwin.open(
                    $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                        | O_CLOEXEC)
            }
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
    /// Returns the count of special files skipped (stage
    /// 65): import staging must count them like the
    /// archive form does, or a generic/native folder
    /// backup carrying a FIFO in a part verified
    /// complete over its omission. Callers copying a
    /// live/staged tree may discard the count.
    @discardableResult
    public static func copyDirectoryContents(
        from sourcePath: String,
        to destinationPath: String,
        protectedTopLevel: Set<String> = [AppPathSafety.containerMetadataFileName],
        overwriteExisting: Bool = true
    ) throws -> Int {
        // Stage 46: the destination tree is not trusted
        // either. A symlink planted in the live tree where
        // the backup has a real directory (Library/
        // Preferences -> elsewhere) made preserveExtra
        // restore write through it into the target, and
        // chmod the target. The root itself must be a real
        // directory; a symlinked subdirectory is replaced
        // by the real directory the backup carries, exactly
        // as exactRestore's purge unlinks it first.
        try ensureRealDirectory(
            atPath: destinationPath, replaceSymlink: false)

        var skippedSpecials = 0
        let relativePaths = try TreeSignatureEngine.sortedRelativePaths(at: sourcePath)
        for relative in relativePaths {
            let first = relative.split(separator: "/").first.map(String.init) ?? relative
            // Case-folded (stage 37, see sortedRelativePaths).
            if protectedTopLevel.contains(where: {
                $0.lowercased() == first.lowercased()
            }) { continue }

            let srcItem = (sourcePath as NSString).appendingPathComponent(relative)
            let dstItem = (destinationPath as NSString).appendingPathComponent(relative)
            guard case .success(let st) = PosixStat.lstat(path: srcItem) else {
                throw AppEngineError.ioFailed("Cannot inspect source item \(relative)")
            }
            if st.isUnsupportedSpecial {
                skippedSpecials += 1
                continue
            }

            if st.isDirectory {
                try ensureParentChain(
                    destinationRoot: destinationPath,
                    relative: relative)
                try ensureRealDirectory(
                    atPath: dstItem, replaceSymlink: true)
                _ = dstItem.withCString { Darwin.chmod($0, mode_t((st.permissions & 0o777) | 0o700)) }
            } else if st.isRegular {
                try ensureParentChain(
                    destinationRoot: destinationPath,
                    relative: relative)
                // Stage 48: lstat, not fileExists (a dangling
                // symlink read as absent and was replaced
                // despite overwriteExisting=false), and a
                // destination directory is refused instead of
                // recursively deleted by removeItem — under
                // preserveExtra a backed-up file landing on a
                // live directory silently erased its subtree.
                if case .success(let dstStat) =
                    PosixStat.lstat(path: dstItem) {
                    if !overwriteExisting { continue }
                    guard !dstStat.isDirectory else {
                        throw AppEngineError.ioFailed(
                            "Cannot replace directory \(relative) with a file")
                    }
                    guard dstItem.withCString({
                        Darwin.unlink($0)
                    }) == 0 else {
                        throw AppEngineError.ioFailed(
                            "Cannot replace \(relative)")
                    }
                }
                // Descriptor copy (stage 45):
                // Data(contentsOf:) followed a symlink
                // swapped in after the lstat (reading
                // outside the source tree into the
                // destination) and blocked on a swapped
                // FIFO. O_NOFOLLOW|O_NONBLOCK + fstat
                // proves the regular file actually copied.
                try BackupImporter.copyRegularFileNoFollow(
                    from: srcItem, to: dstItem)
                _ = dstItem.withCString { Darwin.chmod($0, mode_t((st.permissions & 0o777) | 0o600)) }
            } else if st.isSymlink {
                guard let linkTarget = AppPathSafety.readSymlinkTarget(path: srcItem) else {
                    throw AppEngineError.ioFailed(
                        "Cannot read symlink \(relative)")
                }
                try ensureParentChain(
                    destinationRoot: destinationPath,
                    relative: relative)
                if case .success(let dstStat) =
                    PosixStat.lstat(path: dstItem) {
                    if !overwriteExisting { continue }
                    guard !dstStat.isDirectory else {
                        throw AppEngineError.ioFailed(
                            "Cannot replace directory \(relative) with a symlink")
                    }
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
        return skippedSpecials
    }

    /// Creates `path` as a real directory. An existing
    /// symlink is unlinked and replaced only when
    /// `replaceSymlink` (a subdirectory the source carries
    /// as a real directory); otherwise it throws, so a
    /// symlinked destination root is never written through.
    private static func ensureRealDirectory(
        atPath path: String, replaceSymlink: Bool
    ) throws {
        switch PosixStat.lstat(path: path) {
        case .success(let st) where st.isDirectory:
            return
        case .success(let st) where st.isSymlink:
            guard replaceSymlink else {
                throw AppEngineError.protectedSystemPath(path)
            }
            guard path.withCString({ Darwin.unlink($0) }) == 0
            else {
                throw AppEngineError.ioFailed(
                    "Cannot replace symlinked directory \(path)")
            }
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: false)
        case .success:
            throw AppEngineError.ioFailed(
                "Destination is not a directory: \(path)")
        case .failure(let err)
        where err.posixErrno == ENOENT
            || err.posixErrno == ENOTDIR:
            try FileManager.default.createDirectory(
                atPath: path, withIntermediateDirectories: true)
            // createDirectory follows a symlink swapped in
            // for the final component; prove the result.
            guard case .success(let st) =
                    PosixStat.lstat(path: path),
                  st.isDirectory else {
                throw AppEngineError.protectedSystemPath(path)
            }
        case .failure(let err):
            throw err
        }
    }

    /// Every existing ancestor of `relative` below the
    /// destination root must be a real directory before a
    /// child is written under it (stage 46, see above).
    private static func ensureParentChain(
        destinationRoot: String, relative: String
    ) throws {
        let components = relative.split(separator: "/")
            .map(String.init).dropLast()
        var current = destinationRoot
        for component in components {
            current = (current as NSString)
                .appendingPathComponent(component)
            try ensureRealDirectory(
                atPath: current, replaceSymlink: true)
        }
    }

    /// Creates a standard subdirectory (Library/Preferences,
    /// Library/Caches, ...) below a real root without ever
    /// writing through a symlink: a symlinked component —
    /// restored from the backup or planted in the live tree —
    /// is replaced by the real directory, exactly as a
    /// symlinked destination subdirectory is in
    /// copyDirectoryContents. Plain createDirectory with
    /// intermediates followed the link and created the
    /// directory in its target, outside the container
    /// (stage 47).
    public static func ensureStandardSubdirectory(
        rootPath: String, relativePath: String
    ) throws {
        try ensureRealDirectory(
            atPath: rootPath, replaceSymlink: false)
        var current = rootPath
        for component in relativePath.split(separator: "/")
            .map(String.init) {
            guard component != ".", component != "..",
                  !component.isEmpty else {
                throw AppEngineError.ioFailed(
                    "Invalid standard subdirectory \(relativePath)")
            }
            current = (current as NSString)
                .appendingPathComponent(component)
            try ensureRealDirectory(
                atPath: current, replaceSymlink: true)
        }
    }

    /// Creates a destination root as a real directory: a
    /// symlinked or non-directory root throws instead of
    /// being written through or replaced (stage 47; the
    /// group-container root of a restore).
    public static func ensureDestinationRoot(
        atPath path: String
    ) throws {
        try ensureRealDirectory(
            atPath: path, replaceSymlink: false)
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
        // Stage 46: canonicalPath resolves a symlinked
        // final component, so the ancestry check on the
        // canonical spelling passed and the purge emptied
        // the symlink's target. The named root itself must
        // be a real directory; a proven-missing root is
        // already empty (rollback purges parts the live
        // container may never have had).
        switch PosixStat.lstat(path: directoryPath) {
        case .success(let st) where st.isDirectory:
            break
        case .success:
            throw AppEngineError.protectedSystemPath(directoryPath)
        case .failure(let err)
        where err.posixErrno == ENOENT
            || err.posixErrno == ENOTDIR:
            return PurgeOutcome(
                deletedLogicalBytes: 0,
                deletedAllocatedBytes: 0, deletedItems: 0,
                failedPaths: [], cancelled: false)
        case .failure(let err):
            throw err
        }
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
            throw AppEngineError.ioFailed(String(
                format: NSLocalizedString(
                    "cleaner.failure.cannot_open_format", comment: ""),
                directoryPath, String(cString: strerror(code))))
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
        skippedNewer: inout Int,
        depth: Int = 0
    ) {
        // Recursion bound (stage 18): descriptor-relative
        // creation can nest far deeper than PATH_MAX allows a
        // path to name, and unbounded recursion on such a tree
        // crashes the process instead of failing the entry.
        // Past the cap the subtree is left untouched and
        // recorded failed; ancestors then fail their rmdir
        // honestly too. 512 levels is far beyond any real
        // cache tree and keeps stack + open-fd use bounded.
        guard depth <= 512 else {
            Darwin.close(fd)
            failedPaths.append(displayPath)
            return
        }
        guard let stream = Darwin.fdopendir(fd) else {
            Darwin.close(fd)
            failedPaths.append(displayPath)
            return
        }
        defer { Darwin.closedir(stream) }
        let dirFD = Darwin.dirfd(stream)

        Darwin.rewinddir(stream)
        var names: [String] = []
        errno = 0
        while let entryPtr = Darwin.readdir(stream) {
            if cancellation?.isCancelled == true || Task.isCancelled {
                wasCancelled = true
                return
            }
            let name = HardLinkDeduplicatingWalker.direntName(entryPtr)
            // errno must be 0 before every readdir, including
            // after a skipped entry: a successful readdir is not
            // guaranteed to leave errno untouched, and a stale
            // value would read as a partial listing at EOF.
            errno = 0
            if name == "." || name == ".." || name.isEmpty { continue }
            // Case-folded (stage 37): a case-variant spelling
            // of a protected name (container metadata, StoreKit,
            // LCContainerInfo.plist) is the same APFS file and
            // must survive the purge exactly like the canonical
            // spelling.
            if protectedNames.contains(where: {
                $0.lowercased() == name.lowercased()
            }) { continue }
            names.append(name)
        }
        if errno != 0 {
            // Partial listing: purging only what was seen would
            // report cleaned while unseen items remain.
            failedPaths.append(displayPath)
            return
        }

        for name in names {
            if cancellation?.isCancelled == true || Task.isCancelled {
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
                        let code = errno
                        if code != ENOENT {
                            failedPaths.append(childPath)
                        }
                        continue
                    }
                    // TOCTOU: the name may have been swapped for a
                    // different directory between fstatat and
                    // openat. Only purge the inode that was
                    // stat'ed (and mtime-checked); a swap-in is a
                    // failure, never purged on the old verdict.
                    guard case .success(let opened) =
                            PosixStat.fstat(fd: childFD),
                          opened.isDirectory,
                          opened.device == st.device,
                          opened.inode == st.inode
                    else {
                        Darwin.close(childFD)
                        failedPaths.append(childPath)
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
                        skippedNewer: &skippedNewer,
                        depth: depth + 1
                    )
                    if wasCancelled { return }
                    if modifiedAfterCutoff || skippedNewer > skippedBefore {
                        // Directory itself or something inside it is newer
                        // than the scan; keep the directory.
                        if modifiedAfterCutoff { skippedNewer += 1 }
                        continue
                    }
                    // Stage 35: re-verify the name still names
                    // the directory just purged before rmdir —
                    // a swap-in empty directory under the same
                    // name was removed and counted as cleaned.
                    switch PosixStat.fstatat(dirFD: dirFD, name: name) {
                    case .success(let now)
                    where now.isDirectory
                        && now.device == st.device
                        && now.inode == st.inode:
                        break
                    case .failure(let err)
                    where err.posixErrno == ENOENT:
                        continue
                    default:
                        failedPaths.append(childPath)
                        continue
                    }
                    let (rc, code) = name.withCString {
                        let r = Darwin.unlinkat(dirFD, $0, AT_REMOVEDIR)
                        return (r, errno)
                    }
                    if rc == 0 {
                        deletedCount += 1
                    } else if code != ENOENT {
                        failedPaths.append(childPath)
                    }
                } else if st.isRegular {
                    // Same TOCTOU guard as deleteCustomFileFD:
                    // open O_NOFOLLOW|O_NONBLOCK (a swapped-in
                    // fifo must not block the purge), fstat the
                    // descriptor, and only unlink when it is the
                    // inode that was stat'ed and mtime-checked;
                    // after unlinkat its nlink must have dropped
                    // by exactly one, else a swap-in was removed
                    // and that is a failure, never counted. An
                    // unreadable file (EACCES/EPERM) or fd
                    // exhaustion (EMFILE/ENFILE) falls back to the
                    // name unlink: directory write permission is
                    // what authorizes deletion, and refusing
                    // would strand caches the purge used to clean.
                    let fileFD = name.withCString {
                        Darwin.openat(
                            dirFD, $0,
                            O_RDONLY | O_NOFOLLOW | O_NONBLOCK
                                | O_CLOEXEC)
                    }
                    if fileFD < 0 {
                        let code = errno
                        if code == ENOENT {
                            continue
                        }
                        guard code == EACCES || code == EPERM
                                || code == EMFILE || code == ENFILE
                        else {
                            failedPaths.append(childPath)
                            continue
                        }
                        // Stage 36: identity re-check before the
                        // name unlink, as for directories and
                        // symlinks (stage 35) — this fallback was
                        // the one purge path that unlinked by
                        // name on the listing stat alone, so a
                        // swap-in after the failed open was
                        // deleted and counted as the stat'ed
                        // file. A same-inode overwrite past the
                        // cutoff is kept, like the fd path.
                        var verified = st
                        switch PosixStat.fstatat(
                            dirFD: dirFD, name: name) {
                        case .success(let now)
                        where now.isRegular
                            && now.device == st.device
                            && now.inode == st.inode:
                            verified = now
                            if let skipModifiedAfter,
                               Double(now.mtimeSec)
                                   + Double(now.mtimeNsec) / 1e9
                                   > skipModifiedAfter
                                       .timeIntervalSince1970 {
                                skippedNewer += 1
                                continue
                            }
                        case .failure(let err)
                        where err.posixErrno == ENOENT:
                            continue
                        default:
                            failedPaths.append(childPath)
                            continue
                        }
                        let (rc, unlinkCode) = name.withCString {
                            let r = Darwin.unlinkat(dirFD, $0, 0)
                            return (r, errno)
                        }
                        if rc == 0 {
                            deletedCount += 1
                            if verified.nlink <= 1 {
                                let key = verified.identityKey
                                if !seenIdentities.contains(key) {
                                    seenIdentities.insert(key)
                                    deletedLogical &+=
                                        verified.logicalSize
                                    deletedAllocated &+=
                                        verified.allocatedBytes
                                }
                            }
                        } else if unlinkCode != ENOENT {
                            failedPaths.append(childPath)
                        }
                        continue
                    }
                    guard case .success(let opened) =
                            PosixStat.fstat(fd: fileFD),
                          opened.isRegular,
                          opened.device == st.device,
                          opened.inode == st.inode
                    else {
                        Darwin.close(fileFD)
                        failedPaths.append(childPath)
                        continue
                    }
                    if let skipModifiedAfter,
                       Double(opened.mtimeSec)
                           + Double(opened.mtimeNsec) / 1e9
                           > skipModifiedAfter
                               .timeIntervalSince1970 {
                        // Same inode, overwritten after the scan
                        // (the fstatat mtime predated the write).
                        Darwin.close(fileFD)
                        skippedNewer += 1
                        continue
                    }
                    let (rc, code) = name.withCString {
                        let r = Darwin.unlinkat(dirFD, $0, 0)
                        return (r, errno)
                    }
                    if rc != 0 {
                        Darwin.close(fileFD)
                        if code != ENOENT {
                            failedPaths.append(childPath)
                        }
                        continue
                    }
                    let verified: Bool
                    if case .success(let after) =
                        PosixStat.fstat(fd: fileFD) {
                        verified = after.inode == opened.inode
                            && after.nlink == opened.nlink - 1
                    } else {
                        verified = false
                    }
                    Darwin.close(fileFD)
                    guard verified else {
                        failedPaths.append(childPath)
                        continue
                    }
                    deletedCount += 1
                    // Bytes are freed only when the LAST link
                    // goes (Grok R2 Low8): measure dedups a
                    // hardlinked inode once, but counting its
                    // bytes at every unlink — or at an unlink
                    // while links outside the purge remain —
                    // overstates freed space. nlink==1 here is
                    // exactly the last-link deletion; seen set
                    // stays as belt-and-braces dedup.
                    if opened.nlink <= 1 {
                        let key = opened.identityKey
                        if !seenIdentities.contains(key) {
                            seenIdentities.insert(key)
                            deletedLogical &+= opened.logicalSize
                            deletedAllocated &+=
                                opened.allocatedBytes
                        }
                    }
                } else {
                    // Symlink/fifo/socket: unlink the name itself,
                    // never follow it. No bytes are counted.
                    // Stage 35: identity re-check first, as for
                    // directories above — a swapped-in name is
                    // a failure, never counted deleted.
                    switch PosixStat.fstatat(dirFD: dirFD, name: name) {
                    case .success(let now)
                    where now.device == st.device
                        && now.inode == st.inode
                        && now.fileType == st.fileType:
                        break
                    case .failure(let err)
                    where err.posixErrno == ENOENT:
                        continue
                    default:
                        failedPaths.append(childPath)
                        continue
                    }
                    let (rc, code) = name.withCString {
                        let r = Darwin.unlinkat(dirFD, $0, 0)
                        return (r, errno)
                    }
                    if rc == 0 {
                        deletedCount += 1
                    } else if code != ENOENT {
                        failedPaths.append(childPath)
                    }
                }
            }
        }
    }
}

// MARK: - FD-based measure/purge (lease descriptor walk)
//
// Plain-path access under a consumed sandbox extension is not
// guaranteed on device (0.3.5 cleaner scanned 0 containers while
// the fd-based banner probe listed App Data fine). These variants
// never touch a path: every step is openat(O_NOFOLLOW) from a
// borrowed lease descriptor, so ancestry is proven by the walk.

extension HardLinkDeduplicatingWalker {
    /// Independent descriptor for the same directory: `openat(".")`
    /// creates a new open file description with its own seek offset.
    /// A plain dup shares the description, so readdir on one dup
    /// moves every other dup (and the grant) toward EOF.
    static func independentDirectoryFD(_ fd: Int32) -> Int32 {
        ".".withCString {
            Darwin.openat(
                fd, $0,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
    }

    /// A single path component safe to hand to `openat`: never
    /// empty, `.`/`..`, or containing a separator/NUL (a leading
    /// slash is a separator, so absolute components are rejected
    /// too). Without this, `..` would walk out of the leased root.
    public static func isValidRelativeComponent(_ component: String) -> Bool {
        !component.isEmpty
            && component != "."
            && component != ".."
            && !component.contains("/")
            && !component.contains("\0")
    }

    /// Opens `components` below `rootFD` descriptor-by-descriptor.
    /// Every component is validated first; an invalid component
    /// fails with `EINVAL` before anything is opened. Returns -1
    /// with errno set on failure; caller closes.
    public static func openRelativeDirectory(
        rootFD: Int32, components: [String]
    ) -> Int32 {
        guard components.allSatisfy(isValidRelativeComponent) else {
            errno = EINVAL
            return -1
        }
        var current = independentDirectoryFD(rootFD)
        guard current >= 0 else { return -1 }
        for component in components {
            let next = component.withCString {
                Darwin.openat(
                    current, $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            let code = errno
            Darwin.close(current)
            guard next >= 0 else {
                errno = code
                return -1
            }
            current = next
        }
        return current
    }

    /// Measures the tree under a borrowed directory descriptor.
    /// The descriptor is dup'd; the caller's fd stays open.
    ///
    /// Depth-first with an explicit frame stack: only the ancestor
    /// chain holds open descriptors, so peak fd use is O(depth).
    /// The previous breadth-style pending list opened every sibling
    /// subdirectory up front and could hit EMFILE on wide trees,
    /// silently under-counting the rest as inaccessible.
    public static func measureTreeFD(
        rootFD: Int32,
        displayPath: String,
        seenIdentities: inout Set<FileIdentityKey>,
        cancellation: AppCancellationToken? = nil
    ) -> TreeMeasurement {
        var logicalBytes: UInt64 = 0
        var allocatedBytes: UInt64 = 0
        var fileCount = 0
        var directoryCount = 0
        var symlinkCount = 0
        var duplicates = 0
        var inaccessible = 0
        var checkedSteps = 0

        func result(cancelled: Bool) -> TreeMeasurement {
            TreeMeasurement(
                logicalBytes: logicalBytes,
                allocatedBytes: allocatedBytes,
                fileCount: fileCount,
                directoryCount: directoryCount,
                symlinkCount: symlinkCount,
                hardLinkDuplicatesSkipped: duplicates,
                inaccessibleCount: inaccessible,
                cancelled: cancelled)
        }

        let rootDup = independentDirectoryFD(rootFD)
        guard rootDup >= 0 else {
            inaccessible = 1
            return result(cancelled: false)
        }

        // One frame per ancestor directory, holding only its fd.
        // Names are read up front through a transient stream
        // (memory O(siblings) per level) so children can be
        // visited one at a time without holding their descriptors
        // open; no DIR pointer is retained in the stack.
        // No path is retained per frame (stage 19): the walk
        // never reports paths, and keeping a growing display
        // path in every ancestor frame made memory O(depth^2)
        // on descriptor-nested trees. Depth is capped like
        // purge (512): past it the subtree is inaccessible,
        // never an unbounded fd stack ending in EMFILE noise.
        struct Frame {
            let fd: Int32
            let depth: Int
            let names: [String]
            var index: Int
        }
        var frameCancelled = false
        func makeFrame(fd: Int32, depth: Int) -> Frame? {
            let streamFD = independentDirectoryFD(fd)
            guard streamFD >= 0,
                  let stream = Darwin.fdopendir(streamFD)
            else {
                if streamFD >= 0 { Darwin.close(streamFD) }
                Darwin.close(fd)
                return nil
            }
            Darwin.rewinddir(stream)
            var names: [String] = []
            errno = 0
            while let entryPtr = Darwin.readdir(stream) {
                if cancellation?.isCancelled == true
                    || Task.isCancelled {
                    Darwin.closedir(stream)
                    Darwin.close(fd)
                    frameCancelled = true
                    return nil
                }
                let name = direntName(entryPtr)
                // errno = 0 before every readdir, skipped
                // entries included (see purgeOpenDirectory).
                errno = 0
                if name == "." || name == ".." || name.isEmpty { continue }
                names.append(name)
            }
            let readError = errno
            Darwin.closedir(stream)
            if readError != 0 {
                // readdir failed mid-listing: the names are a
                // partial view, never a complete measure.
                Darwin.close(fd)
                return nil
            }
            return Frame(fd: fd, depth: depth, names: names, index: 0)
        }
        func closeStack(_ stack: [Frame]) {
            for frame in stack { Darwin.close(frame.fd) }
        }

        guard let rootFrame = makeFrame(fd: rootDup, depth: 0) else {
            if frameCancelled { return result(cancelled: true) }
            inaccessible = 1
            return result(cancelled: false)
        }
        var stack: [Frame] = [rootFrame]
        while !stack.isEmpty {
            if cancellation?.isCancelled == true || Task.isCancelled {
                closeStack(stack)
                return result(cancelled: true)
            }
            let top = stack.count - 1
            guard stack[top].index < stack[top].names.count else {
                Darwin.close(stack[top].fd)
                stack.removeLast()
                continue
            }
            let name = stack[top].names[stack[top].index]
            stack[top].index += 1
            let dirFD = stack[top].fd
            let depth = stack[top].depth
            checkedSteps += 1
            if checkedSteps % 64 == 0,
               cancellation?.isCancelled == true {
                closeStack(stack)
                return result(cancelled: true)
            }
            switch PosixStat.fstatat(dirFD: dirFD, name: name) {
            case .failure(let err):
                if err.posixErrno != ENOENT { inaccessible += 1 }
            case .success(let st):
                if st.isRegular {
                    fileCount += 1
                    let key = st.identityKey
                    if seenIdentities.contains(key) {
                        duplicates += 1
                    } else {
                        seenIdentities.insert(key)
                        logicalBytes &+= st.logicalSize
                        allocatedBytes &+= st.allocatedBytes
                    }
                } else if st.isDirectory {
                    directoryCount += 1
                    let childFD = name.withCString {
                        Darwin.openat(
                            dirFD, $0,
                            O_RDONLY | O_DIRECTORY | O_NOFOLLOW
                                | O_CLOEXEC)
                    }
                    if childFD < 0 {
                        // ENOTDIR = swapped for a non-directory
                        // after fstatat: unmeasured, not complete
                        // (stage 20). Only ENOENT is benign.
                        let code = errno
                        if code != ENOENT {
                            inaccessible += 1
                        }
                    } else if depth >= 512 {
                        Darwin.close(childFD)
                        inaccessible += 1
                    } else if let frame = makeFrame(
                        fd: childFD, depth: depth + 1) {
                        stack.append(frame)
                    } else if frameCancelled {
                        closeStack(stack)
                        return result(cancelled: true)
                    } else {
                        inaccessible += 1
                    }
                } else if st.isSymlink {
                    symlinkCount += 1
                }
            }
        }
        return result(cancelled: false)
    }
}

extension SafeTreeOperations {
    /// FD variant of `purgeDirectoryContents`: empties the tree
    /// under a borrowed descriptor, identity-checked by fstat.
    public static func purgeDirectoryContentsFD(
        rootFD: Int32,
        displayPath: String,
        expectedDevice: UInt64? = nil,
        expectedInode: UInt64? = nil,
        protectedTopLevel: Set<String> = [
            AppPathSafety.containerMetadataFileName
        ],
        cancellation: AppCancellationToken? = nil,
        skipModifiedAfter: Date? = nil
    ) throws -> PurgeOutcome {
        let dupFD = HardLinkDeduplicatingWalker.independentDirectoryFD(rootFD)
        guard dupFD >= 0 else {
            let code = errno
            throw AppEngineError.ioFailed(
                String(
                    format: NSLocalizedString(
                        "cleaner.failure.cannot_open_format",
                        comment: ""),
                    displayPath,
                    String(cString: strerror(code))))
        }
        if let expectedDevice, let expectedInode {
            guard case .success(let st) = PosixStat.fstat(fd: dupFD),
                  st.isDirectory,
                  st.device == expectedDevice,
                  st.inode == expectedInode
            else {
                Darwin.close(dupFD)
                throw AppEngineError.targetChangedSinceScan(displayPath)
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
            fd: dupFD,
            displayPath: displayPath,
            protectedNames: protectedTopLevel,
            seenIdentities: &seenIdentities,
            deletedLogical: &deletedLogical,
            deletedAllocated: &deletedAllocated,
            deletedCount: &deletedCount,
            failedPaths: &failedPaths,
            cancellation: cancellation,
            wasCancelled: &wasCancelled,
            skipModifiedAfter: skipModifiedAfter,
            skippedNewer: &skippedNewer)
        return PurgeOutcome(
            deletedLogicalBytes: deletedLogical,
            deletedAllocatedBytes: deletedAllocated,
            deletedItems: deletedCount,
            failedPaths: failedPaths,
            cancelled: wasCancelled,
            skippedNewerItems: skippedNewer)
    }
}
