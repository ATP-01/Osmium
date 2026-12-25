//
//  POSIXFileIO.swift
//  Osmium
//
//  Generation-stamped POSIX descriptor I/O adapted from WQ Files
//  (WQHexViewer.m `wqh_open_snapshot`/`wqh_pread`, WQAccess.m `wq_file_version`,
//  WQAccessSafety.h `WQCanonicalVarPath`, WQMediaStream.m `WQMediaSameGeneration`).
//

import Darwin
import Foundation

/// Injectable low-level `pread` / `pwrite` hooks so unit tests can deterministically
/// inject short reads, `EINTR`, or write failures without mocking the file system.
public struct POSIXIOHooks: Sendable {
    public typealias PreadClosure = @Sendable (_ fd: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int
    public typealias PwriteClosure = @Sendable (_ fd: Int32, _ buffer: UnsafeRawPointer, _ count: Int, _ offset: off_t) -> Int

    public let pread: PreadClosure
    public let pwrite: PwriteClosure

    public init(
        pread: @escaping PreadClosure = { fd, buf, count, offset in
            Darwin.pread(fd, buf, count, offset)
        },
        pwrite: @escaping PwriteClosure = { fd, buf, count, offset in
            Darwin.pwrite(fd, buf, count, offset)
        }
    ) {
        self.pread = pread
        self.pwrite = pwrite
    }

    public static let system = POSIXIOHooks()
}

public enum POSIXFileIO {
    /// Apple's documented `/var` -> `/private/var` canonicalization, matching `WQCanonicalVarPath`.
    public static func canonicalVarPath(_ path: String) -> String {
        if path == "/var" || path.hasPrefix("/var/") {
            return "/private" + path
        }
        return path
    }

    public static func canonicalVarURL(_ url: URL) -> URL {
        URL(fileURLWithPath: canonicalVarPath(url.path))
    }

    public static func isRegularFile(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFREG
    }

    public static func isDirectory(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFDIR
    }

    public static func isSymbolicLink(_ st: stat) -> Bool {
        (st.st_mode & S_IFMT) == S_IFLNK
    }

    public static func errnoMessage(_ code: Int32) -> String {
        if let cString = strerror(code) {
            return String(cString: cString)
        }
        return "errno \(code)"
    }

    public static func generationStamp(from st: stat) -> FileGenerationStamp? {
        guard isRegularFile(st), st.st_size >= 0 else { return nil }
        return FileGenerationStamp(
            device: Int64(st.st_dev),
            inode: UInt64(st.st_ino),
            size: UInt64(st.st_size),
            modifiedSeconds: Int64(st.st_mtimespec.tv_sec),
            modifiedNanoseconds: Int64(st.st_mtimespec.tv_nsec)
        )
    }

    /// Captures a regular file's generation stamp via `lstat`, refusing symlinks and directories.
    public static func captureGeneration(at url: URL) throws -> FileGenerationStamp {
        let canonical = canonicalVarURL(url)
        var st = stat()
        let rc: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.lstat(ptr, &st)
        }
        if rc != 0 {
            let err = errno
            if err == ENOENT {
                throw EditorError.fileNotFound(canonical.path)
            }
            throw EditorError.posixFailure(operation: "lstat", code: err, message: errnoMessage(err))
        }
        guard let stamp = generationStamp(from: st) else {
            throw EditorError.notARegularFile(canonical.path)
        }
        return stamp
    }

    /// Captures a regular file's generation stamp from an already-open descriptor via `fstat`.
    public static func captureGeneration(fd: Int32, pathForError: String = "<fd>") throws -> FileGenerationStamp {
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            throw EditorError.posixFailure(operation: "fstat", code: err, message: errnoMessage(err))
        }
        guard let stamp = generationStamp(from: st) else {
            throw EditorError.notARegularFile(pathForError)
        }
        return stamp
    }

    /// Opens a read-only descriptor for a regular file without following a final symlink.
    public static func openRegularForReading(at url: URL) throws -> Int32 {
        let canonical = canonicalVarURL(url)
        let fd: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else {
                errno = EINVAL
                return -1
            }
            return Darwin.open(ptr, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        }
        if fd < 0 {
            let err = errno
            if err == ENOENT {
                throw EditorError.fileNotFound(canonical.path)
            }
            if err == ELOOP {
                throw EditorError.notARegularFile(canonical.path)
            }
            throw EditorError.posixFailure(operation: "open", code: err, message: errnoMessage(err))
        }
        var st = stat()
        if Darwin.fstat(fd, &st) != 0 || !isRegularFile(st) {
            let err = errno
            Darwin.close(fd)
            if !isRegularFile(st) {
                throw EditorError.notARegularFile(canonical.path)
            }
            throw EditorError.posixFailure(operation: "fstat", code: err, message: errnoMessage(err))
        }
        return fd
    }

    /// Opens a read-only descriptor verified against `expectedGeneration` (`wqh_open_snapshot`).
    /// Fails closed with `.generationChanged` if device, inode, size, or mtime changed.
    public static func openSnapshot(at url: URL, expectedGeneration: FileGenerationStamp) throws -> Int32 {
        let fd = try openRegularForReading(at: url)
        do {
            let actual = try captureGeneration(fd: fd, pathForError: url.path)
            guard actual == expectedGeneration else {
                Darwin.close(fd)
                throw EditorError.generationChanged(
                    "The file changed while it was being read. Reopen it before continuing."
                )
            }
            return fd
        } catch {
            Darwin.close(fd)
            throw error
        }
    }

    /// Range read loop handling `EINTR` and short reads (`wqh_pread`).
    /// When `requireExactLength` is true, returns `.shortRead` if EOF arrives before `length` bytes.
    public static func preadRange(
        fd: Int32,
        offset: UInt64,
        length: Int,
        requireExactLength: Bool = false,
        hooks: POSIXIOHooks = .system
    ) throws -> Data {
        guard length >= 0 else {
            throw EditorError.invalidInput("Read length must be non-negative.")
        }
        if length == 0 {
            return Data()
        }
        guard offset <= UInt64(Int64.max) else {
            throw EditorError.invalidInput("Read offset exceeds off_t range.")
        }

        var buffer = Data(count: length)
        var got = 0
        try buffer.withUnsafeMutableBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while got < length {
                let remaining = length - got
                let nextOffset = offset + UInt64(got)
                guard nextOffset <= UInt64(Int64.max) else {
                    throw EditorError.invalidInput("Read offset overflowed off_t.")
                }
                let n = hooks.pread(fd, base.advanced(by: got), remaining, off_t(nextOffset))
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw EditorError.posixFailure(operation: "pread", code: err, message: errnoMessage(err))
                }
                if n == 0 {
                    break
                }
                got += n
            }
        }
        if requireExactLength && got != length {
            throw EditorError.shortRead(expected: length, actual: got)
        }
        if got < length {
            buffer.count = got
        }
        return buffer
    }

    /// Full `pwrite` loop handling `EINTR` and partial writes.
    public static func pwriteAll(
        fd: Int32,
        offset: UInt64,
        data: Data,
        hooks: POSIXIOHooks = .system
    ) throws {
        if data.isEmpty { return }
        guard offset <= UInt64(Int64.max) else {
            throw EditorError.invalidInput("Write offset exceeds off_t range.")
        }
        var written = 0
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            while written < data.count {
                let remaining = data.count - written
                let nextOffset = offset + UInt64(written)
                guard nextOffset <= UInt64(Int64.max) else {
                    throw EditorError.invalidInput("Write offset overflowed off_t.")
                }
                let n = hooks.pwrite(fd, base.advanced(by: written), remaining, off_t(nextOffset))
                if n < 0 {
                    let err = errno
                    if err == EINTR { continue }
                    throw EditorError.posixFailure(operation: "pwrite", code: err, message: errnoMessage(err))
                }
                if n == 0 {
                    throw EditorError.posixFailure(operation: "pwrite", code: EIO, message: errnoMessage(EIO))
                }
                written += n
            }
        }
    }

    /// Flushes descriptor data to stable storage (`F_FULLFSYNC` with `fsync` fallback).
    public static func syncDescriptor(_ fd: Int32) throws {
        if Darwin.fcntl(fd, F_FULLFSYNC) == 0 {
            return
        }
        if Darwin.fsync(fd) == 0 {
            return
        }
        let err = errno
        throw EditorError.posixFailure(operation: "fsync", code: err, message: errnoMessage(err))
    }

    /// Syncs a directory's entries after a rename/unlink.
    public static func syncDirectory(at directoryURL: URL) {
        let canonical = canonicalVarURL(directoryURL)
        let fd: Int32 = canonical.withUnsafeFileSystemRepresentation { ptr in
            guard let ptr else { return -1 }
            return Darwin.open(ptr, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        _ = Darwin.fcntl(fd, F_FULLFSYNC)
        _ = Darwin.fsync(fd)
    }

    /// Reads an entire regular file via a single generation-verified descriptor.
    public static func readRegularFileWithGeneration(
        at url: URL,
        maxBytes: Int? = nil,
        hooks: POSIXIOHooks = .system
    ) throws -> (data: Data, generation: FileGenerationStamp) {
        let fd = try openRegularForReading(at: url)
        defer { Darwin.close(fd) }
        let before = try captureGeneration(fd: fd, pathForError: url.path)
        if let maxBytes, before.size > UInt64(maxBytes) {
            throw EditorError.sizeLimitExceeded(limitBytes: maxBytes, actualBytes: Int(min(before.size, UInt64(Int.max))))
        }
        guard before.size <= UInt64(Int.max) else {
            throw EditorError.sizeLimitExceeded(limitBytes: Int.max, actualBytes: Int.max)
        }
        let data = try preadRange(
            fd: fd,
            offset: 0,
            length: Int(before.size),
            requireExactLength: true,
            hooks: hooks
        )
        let after = try captureGeneration(fd: fd, pathForError: url.path)
        guard after == before else {
            throw EditorError.generationChanged(
                "The file changed while it was being read. Open it again."
            )
        }
        return (data, after)
    }
}
