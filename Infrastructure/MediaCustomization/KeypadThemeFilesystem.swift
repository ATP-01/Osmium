// SPDX-License-Identifier: GPL-3.0-only
// Adapted from Facet KeypadThemeStore.swift (GPL-3.0-only).
import Darwin
import Foundation

public struct KeypadThemeWriteCalls: Sendable {
    public var open: @Sendable (String, Int32) -> Int32
    public var truncate: @Sendable (Int32, off_t) -> Int32
    public var write: @Sendable (Int32, UnsafeRawPointer, Int) -> Int
    public var synchronize: @Sendable (Int32) -> Int32
    public var close: @Sendable (Int32) -> Int32

    public init(
        open: @escaping @Sendable (String, Int32) -> Int32 = { Darwin.open($0, $1) },
        truncate: @escaping @Sendable (Int32, off_t) -> Int32 = { Darwin.ftruncate($0, $1) },
        write: @escaping @Sendable (Int32, UnsafeRawPointer, Int) -> Int = { Darwin.write($0, $1, $2) },
        synchronize: @escaping @Sendable (Int32) -> Int32 = { Darwin.fsync($0) },
        close: @escaping @Sendable (Int32) -> Int32 = { Darwin.close($0) }
    ) {
        self.open = open
        self.truncate = truncate
        self.write = write
        self.synchronize = synchronize
        self.close = close
    }
}

/// POSIX metadata and existing-PNG in-place I/O anchored at a caller-authorized
/// Library root. Never creates new system files, follows symlinks, or replaces inodes.
public struct KeypadThemeFilesystem: Sendable {
    public let libraryRootPath: String
    private let writeCalls: KeypadThemeWriteCalls

    public init(
        libraryRoot: String = "/private/var/mobile/Library",
        writeCalls: KeypadThemeWriteCalls = KeypadThemeWriteCalls()
    ) {
        self.libraryRootPath = Self.canonicalSpelling(libraryRoot)
        self.writeCalls = writeCalls
    }

    public static func canonicalSpelling(_ path: String) -> String {
        let trimmed = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        return trimmed.hasPrefix("/var/") ? "/private" + trimmed : trimmed
    }

    public static func cacheDirectories(under libraryRoot: String) -> [String] {
        let canonical = canonicalSpelling(libraryRoot)
        return [8, 9, 10].map { canonical + "/Caches/TelephonyUI-\($0)" }
    }

    private static func isLiteralAbsolutePath(_ path: String) -> Bool {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        return path.hasPrefix("/")
            && !path.utf8.contains(0)
            && parts.dropFirst().allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    private static func kind(_ info: stat) -> KeypadThemeNode.Kind {
        let type = info.st_mode & mode_t(S_IFMT)
        if type == mode_t(S_IFDIR) { return .directory }
        if type == mode_t(S_IFREG) { return .regularFile }
        if type == mode_t(S_IFLNK) { return .symbolicLink }
        return .other
    }

    private static func sameObject(_ left: stat, _ right: stat) -> Bool {
        left.st_dev == right.st_dev
            && left.st_ino == right.st_ino
            && (left.st_mode & mode_t(S_IFMT)) == (right.st_mode & mode_t(S_IFMT))
    }

    private static func description(_ path: String, _ info: stat) -> String {
        "\(path) [type=\(kind(info).rawValue), mode=0\(String(info.st_mode, radix: 8)), size=\(info.st_size), dev=\(info.st_dev), ino=\(info.st_ino)]"
    }

    private static func metadata(_ path: String, followingLink: Bool = false) throws -> stat? {
        var info = stat()
        let result = followingLink ? stat(path, &info) : lstat(path, &info)
        if result == 0 { return info }
        let code = errno
        if code == ENOENT { return nil }
        throw NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSFilePathErrorKey: path,
                NSLocalizedDescriptionKey: "Could not inspect path \(path): \(String(cString: strerror(code))) (errno=\(code))"
            ]
        )
    }

    public func node(at path: String) throws -> KeypadThemeNode? {
        let canonical = Self.canonicalSpelling(path)
        let caches = libraryRootPath + "/Caches"
        let allowed = Self.cacheDirectories(under: libraryRootPath)
        let parent = (canonical as NSString).deletingLastPathComponent
        guard Self.isLiteralAbsolutePath(libraryRootPath),
              Self.isLiteralAbsolutePath(canonical),
              allowed.contains(canonical) || allowed.contains(parent)
        else {
            throw MediaCustomizationError.keypadUnavailable(
                "Path is outside permitted keypad caches: \(path)"
            )
        }

        let cache = allowed.contains(canonical) ? canonical : parent
        var components = [libraryRootPath, caches, cache]
        if canonical != cache {
            components.append(canonical)
        }

        var checked: [(String, stat)] = []
        for (index, component) in components.enumerated() {
            guard let info = try Self.metadata(component) else { return nil }
            let nodeKind = Self.kind(info)
            if nodeKind == .symbolicLink {
                return KeypadThemeNode(
                    kind: .symbolicLink,
                    size: Int(info.st_size),
                    detail: "Symbolic link rejected in keypad path: \(Self.description(component, info))"
                )
            }
            guard index == components.count - 1 || nodeKind == .directory else {
                throw NSError(
                    domain: NSPOSIXErrorDomain,
                    code: Int(ENOTDIR),
                    userInfo: [
                        NSFilePathErrorKey: component,
                        NSLocalizedDescriptionKey: "Intermediate keypad path is not a directory: \(Self.description(component, info))"
                    ]
                )
            }
            checked.append((component, info))
        }

        guard let final = checked.last?.1,
              let followed = try Self.metadata(canonical, followingLink: true),
              Self.sameObject(final, followed)
        else {
            throw MediaCustomizationError.keypadChanged(canonical)
        }

        if canonical != path {
            guard let alias = try Self.metadata(path, followingLink: true),
                  Self.sameObject(final, alias)
            else {
                throw MediaCustomizationError.keypadUnavailable(
                    "Path alias identifies a different filesystem object: \(path)"
                )
            }
        }

        for (component, original) in checked {
            guard let current = try Self.metadata(component),
                  Self.sameObject(original, current)
            else {
                throw MediaCustomizationError.keypadChanged(component)
            }
        }

        return KeypadThemeNode(
            kind: Self.kind(final),
            size: Int(final.st_size),
            detail: Self.description(canonical, final),
            identity: KeypadThemeNode.Identity(final)
        )
    }

    private static func retryInterrupted(_ operation: () -> Int32) -> Int32 {
        var result: Int32
        repeat {
            result = operation()
        } while result < 0 && errno == EINTR
        return result
    }

    private static func writeError(_ operation: String, path: String, code: Int32) -> NSError {
        NSError(
            domain: NSPOSIXErrorDomain,
            code: Int(code),
            userInfo: [
                NSFilePathErrorKey: path,
                "PasscodeThemeOperation": operation,
                NSLocalizedDescriptionKey: "\(operation): \(String(cString: strerror(code))) (errno=\(code)) at \(path)"
            ]
        )
    }

    public func writeExistingPNG(at path: String, data: Data) throws {
        guard PasscodeKeypadEngine.isKeyFilename((path as NSString).lastPathComponent) else {
            throw MediaCustomizationError.keypadUnavailable(
                "Filename is not an allowed keypad digit image: \(path)"
            )
        }
        guard data.count <= PasscodeKeypadEngine.maxFileBytes else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        guard let expected = try node(at: path) else {
            throw MediaCustomizationError.keypadUnavailable("Path does not exist: \(path)")
        }
        guard expected.kind == .regularFile,
              expected.size >= 0,
              expected.size <= PasscodeKeypadEngine.maxFileBytes,
              let identity = expected.identity
        else {
            throw MediaCustomizationError.keypadUnavailable(
                "Expected regular key image within size limit: \(expected.diagnosticDescription)"
            )
        }

        let canonical = Self.canonicalSpelling(path)
        let descriptor = Self.retryInterrupted {
            writeCalls.open(canonical, O_WRONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            throw Self.writeError("open", path: canonical, code: errno)
        }
        var needsClose = true
        defer {
            if needsClose {
                _ = writeCalls.close(descriptor)
            }
        }

        var opened = stat()
        guard Self.retryInterrupted({ fstat(descriptor, &opened) }) == 0 else {
            throw Self.writeError("fstat", path: canonical, code: errno)
        }
        guard Self.kind(opened) == .regularFile,
              KeypadThemeNode.Identity(opened) == identity,
              opened.st_size == off_t(expected.size)
        else {
            throw MediaCustomizationError.keypadChanged(canonical)
        }

        guard let current = try node(at: canonical),
              current.kind == .regularFile,
              current.identity == identity,
              current.size == expected.size
        else {
            throw MediaCustomizationError.keypadChanged(canonical)
        }

        guard Self.retryInterrupted({ writeCalls.truncate(descriptor, 0) }) == 0 else {
            throw Self.writeError("ftruncate", path: canonical, code: errno)
        }

        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let remaining = raw.count - offset
                let written = writeCalls.write(descriptor, base.advanced(by: offset), remaining)
                if written < 0 && errno == EINTR { continue }
                guard written > 0, written <= remaining else {
                    throw Self.writeError("write", path: canonical, code: written < 0 ? errno : EIO)
                }
                offset += written
            }
        }

        guard Self.retryInterrupted({ writeCalls.synchronize(descriptor) }) == 0 else {
            throw Self.writeError("fsync", path: canonical, code: errno)
        }

        needsClose = false
        guard writeCalls.close(descriptor) == 0 else {
            throw Self.writeError("close", path: canonical, code: errno)
        }
    }
}

/// Caller-authorized local POSIX adapter conforming to `KeypadThemeIO`.
public struct AuthorizedKeypadThemeIO: KeypadThemeIO, Sendable {
    private let filesystem: KeypadThemeFilesystem
    private let onPrepareAccess: (@Sendable () throws -> Void)?

    public var libraryRootPath: String { filesystem.libraryRootPath }

    public init(
        authorizedLibraryRoot: MediaAuthorizedRoot,
        writeCalls: KeypadThemeWriteCalls = KeypadThemeWriteCalls(),
        onPrepareAccess: (@Sendable () throws -> Void)? = nil
    ) {
        self.filesystem = KeypadThemeFilesystem(
            libraryRoot: authorizedLibraryRoot.url.path,
            writeCalls: writeCalls
        )
        self.onPrepareAccess = onPrepareAccess
    }

    public func prepareAccess() throws {
        try onPrepareAccess?()
    }

    public func node(at path: String) throws -> KeypadThemeNode? {
        try filesystem.node(at: path)
    }

    public func children(of directory: String, limit: Int) throws -> [String] {
        let fm = FileManager()
        guard let contents = try? fm.contentsOfDirectory(atPath: directory) else {
            throw MediaCustomizationError.keypadUnavailable(directory)
        }
        guard contents.count <= limit else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        return contents
    }

    public func read(_ path: String, limit: Int) throws -> Data {
        guard let node = try node(at: path) else {
            throw MediaCustomizationError.keypadUnavailable("Path does not exist: \(path)")
        }
        guard node.kind == .regularFile, node.size >= 0, node.size <= limit else {
            throw MediaCustomizationError.keypadUnavailable(
                "Expected regular key image within size limit: \(node.diagnosticDescription)"
            )
        }
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        let data = try handle.read(upToCount: limit + 1) ?? Data()
        guard data.count <= limit else {
            throw MediaCustomizationError.keypadLimitsExceeded
        }
        return data
    }

    public func writeExisting(_ path: String, data: Data) throws {
        try filesystem.writeExistingPNG(at: path, data: data)
    }
}
