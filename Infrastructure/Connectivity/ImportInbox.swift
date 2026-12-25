// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (SharedPlistInbox.swift / SharedImportQueue.swift) for Osmium.

import CryptoKit
import Darwin
import Foundation

/// Sealed cross-process attachment inbox.
///
/// Writers create a hidden `.<UUID>.pending` directory protected by `.writer.lock`
/// (`flock(LOCK_EX | LOCK_NB)`), write the validated payload and `entry.json`
/// (`sealed = true`, byte count, SHA-256), `fsync` both files, and atomically publish
/// via `renameat` to `<UUID>`. Readers ignore all hidden, unsealed, symlinked,
/// non-regular, or digest-mismatched entries.
public struct ImportInbox: Sendable {
    private static let maximumMetadataByteCount = 4096
    private static let lockFilename = ".writer.lock"
    private static let pendingRetentionSeconds: TimeInterval = 24 * 60 * 60
    private static let rejectedRetentionSeconds: TimeInterval = 7 * 24 * 60 * 60

    public let directory: URL
    public let container: URL
    public let namespace: String
    public let kind: ImportAttachmentKind

    public init(container: URL, namespace: String, kind: ImportAttachmentKind = .mobileGestaltPlist) throws {
        guard !namespace.isEmpty,
              namespace != ".",
              namespace != "..",
              namespace.utf8.allSatisfy({
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
              })
        else {
            throw ImportInboxError.invalidNamespace(namespace)
        }
        self.container = container
        self.namespace = namespace
        self.kind = kind
        let base = container
            .appendingPathComponent("Osmium/ShareInbox", isDirectory: true)
            .appendingPathComponent(namespace, isDirectory: true)
        if let sub = kind.subdirectoryName {
            self.directory = base.appendingPathComponent(sub, isDirectory: true)
        } else {
            self.directory = base
        }
    }

    // MARK: - Payload Validation

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func validatePayload(_ data: Data, for kind: ImportAttachmentKind) throws {
        guard data.count <= kind.maxByteCount else {
            throw ImportInboxError.payloadTooLarge(limit: kind.maxByteCount)
        }
        switch kind {
        case .mobileGestaltPlist:
            guard let root = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
                  root["CacheExtra"] is [String: Any]
            else {
                throw ImportInboxError.invalidMobileGestaltPlist
            }
        case .wallpaperArchive, .inspectorArchive:
            guard hasValidZIPMagic(data) else {
                throw ImportInboxError.invalidArchive
            }
        case .theme:
            guard !data.isEmpty,
                  (try? JSONSerialization.jsonObject(with: data, options: [])) != nil
            else {
                throw ImportInboxError.invalidJSONPayload
            }
        case .configMigration:
            guard let obj = try? JSONSerialization.jsonObject(with: data, options: []),
                  obj is [String: Any]
            else {
                throw ImportInboxError.invalidJSONPayload
            }
        }
    }

    public static func hasValidZIPMagic(_ data: Data) -> Bool {
        guard data.count >= 4 else { return false }
        let b0 = data[data.startIndex]
        let b1 = data[data.startIndex + 1]
        let b2 = data[data.startIndex + 2]
        let b3 = data[data.startIndex + 3]
        return b0 == 0x50 && b1 == 0x4b && ((b2 == 3 && b3 == 4) || (b2 == 5 && b3 == 6))
    }

    // MARK: - Reading External Coordinated Documents

    public static func readDocument(
        at url: URL,
        kind: ImportAttachmentKind,
        coordinator: NSFileCoordinator = NSFileCoordinator()
    ) throws -> Data {
        guard url.isFileURL else { throw ImportInboxError.invalidQueue }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }

        var info = stat()
        let status = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.lstat($0, &info) } ?? -1
        }
        guard status != 0 || (info.st_mode & S_IFMT) == S_IFREG else {
            throw ImportInboxError.specialFileRejected
        }

        var coordinationError: NSError?
        var result: Result<Data, Error>?
        coordinator.coordinate(readingItemAt: url, options: [], error: &coordinationError) { readableURL in
            result = Result {
                let data = try readLimited(url: readableURL, limit: kind.maxByteCount)
                try validatePayload(data, for: kind)
                return data
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ImportInboxError.invalidQueue }
        return try result.get()
    }

    // MARK: - Enqueue (Sealed Atomic Publication + SHA-256 Deduplication)

    public static func enqueue(
        _ data: Data,
        name: String,
        in inboxes: [ImportInbox],
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> (inbox: ImportInbox, entry: ImportInboxEntry) {
        try checkCancellation()
        var firstError: Error?
        for inbox in inboxes {
            try checkCancellation()
            do {
                let entry = try inbox.enqueue(data, name: name)
                return (inbox, entry)
            } catch {
                if firstError == nil { firstError = error }
            }
        }
        throw firstError ?? ImportInboxError.noAccessibleContainer
    }

    /// Validates, seals, and atomically publishes a memory-backed attachment.
    /// If an identical sealed entry (same SHA-256) is already queued, returns the existing entry.
    public func enqueue(_ data: Data, name: String, now: Date = Date()) throws -> ImportInboxEntry {
        try Self.validatePayload(data, for: kind)
        let digest = Self.sha256Hex(data)

        guard let parent = try openDirectory(create: true) else {
            throw ImportInboxError.invalidQueue
        }
        defer { Darwin.close(parent) }
        _ = cleanupStaleEntries(now: now)

        if let duplicate = try existingSealedEntry(matchingSHA256: digest, in: parent) {
            return duplicate
        }

        let id = UUID()
        let entry = ImportInboxEntry(
            id: id,
            name: Self.displayName(name, fallback: kind.defaultDisplayName),
            kind: kind,
            created: now,
            byteCount: data.count,
            sha256: digest,
            sealed: true
        )
        let metadata = try makeEncoder().encode(entry)
        guard metadata.count <= Self.maximumMetadataByteCount else {
            throw ImportInboxError.invalidQueue
        }

        let staging = "." + id.uuidString + ".pending"
        do {
            guard Darwin.mkdirat(parent, staging, 0o700) == 0 else {
                throw Self.posixError(errno)
            }
            let stagingFD = try Self.openChildDirectory(staging, in: parent)
            defer { Darwin.close(stagingFD) }
            let lockFD = try Self.acquireWriterLock(in: stagingFD)
            defer { Darwin.close(lockFD) }

            try Self.writeAndSync(data, named: kind.payloadFilename, in: stagingFD)
            try Self.writeAndSync(metadata, named: "entry.json", in: stagingFD)

            guard Darwin.renameat(parent, staging, parent, id.uuidString) == 0 else {
                throw Self.posixError(errno)
            }
            return entry
        } catch {
            try? Self.removeDirectory(staging, in: parent)
            throw error
        }
    }

    /// Streams, validates, hashes, seals, and atomically publishes an archive attachment
    /// (`.wallpaperArchive` or `.inspectorArchive`) directly from disk without buffering in RAM.
    public func enqueueArchive(
        at source: URL,
        name: String,
        coordinator: NSFileCoordinator = NSFileCoordinator(),
        now: Date = Date(),
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> ImportInboxEntry {
        guard (kind == .wallpaperArchive || kind == .inspectorArchive), source.isFileURL else {
            throw ImportInboxError.invalidArchive
        }
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        var info = stat()
        if Darwin.lstat(source.path, &info) == 0, (info.st_mode & S_IFMT) != S_IFREG {
            throw ImportInboxError.specialFileRejected
        }

        var coordinationError: NSError?
        var result: Result<ImportInboxEntry, Error>?
        coordinator.coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
            result = Result {
                try publishArchive(from: readable, name: name, now: now, checkCancellation: checkCancellation)
            }
        }
        if let coordinationError { throw coordinationError }
        guard let result else { throw ImportInboxError.invalidArchive }
        return try result.get()
    }

    private func publishArchive(
        from source: URL,
        name: String,
        now: Date,
        checkCancellation: () throws -> Void
    ) throws -> ImportInboxEntry {
        guard let parent = try openDirectory(create: true) else {
            throw ImportInboxError.invalidArchive
        }
        defer { Darwin.close(parent) }
        _ = cleanupStaleEntries(now: now)

        let id = UUID()
        let staging = "." + id.uuidString + ".pending"
        guard Darwin.mkdirat(parent, staging, 0o700) == 0 else {
            throw Self.posixError(errno)
        }
        do {
            let childFD = try Self.openChildDirectory(staging, in: parent)
            defer { Darwin.close(childFD) }
            let lockFD = try Self.acquireWriterLock(in: childFD)
            defer { Darwin.close(lockFD) }

            let inputFD = Darwin.open(source.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
            guard inputFD >= 0 else { throw Self.posixError(errno) }
            defer { Darwin.close(inputFD) }

            let outputFD = Darwin.openat(
                childFD,
                kind.payloadFilename,
                O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
            guard outputFD >= 0 else { throw Self.posixError(errno) }
            defer { Darwin.close(outputFD) }

            let (count, digest) = try Self.copyAndHashArchive(
                from: inputFD,
                to: outputFD,
                limit: kind.maxByteCount,
                checkCancellation: checkCancellation
            )

            if let duplicate = try existingSealedEntry(matchingSHA256: digest, in: parent) {
                try? Self.removeDirectory(staging, in: parent)
                return duplicate
            }

            let entry = ImportInboxEntry(
                id: id,
                name: Self.displayName(name, fallback: kind.defaultDisplayName),
                kind: kind,
                created: now,
                byteCount: count,
                sha256: digest,
                sealed: true
            )
            let metadata = try makeEncoder().encode(entry)
            guard metadata.count <= Self.maximumMetadataByteCount else {
                throw ImportInboxError.invalidArchive
            }
            try Self.writeAndSync(metadata, named: "entry.json", in: childFD)
            try checkCancellation()

            guard Darwin.renameat(parent, staging, parent, id.uuidString) == 0 else {
                throw Self.posixError(errno)
            }
            return entry
        } catch {
            try? Self.removeDirectory(staging, in: parent)
            throw error
        }
    }

    // MARK: - Sealed Enumeration & Reading

    /// Returns only complete, sealed entries. Hidden `.pending`/`.rejected` directories,
    /// unsealed metadata (`sealed == false`), missing/symlinked payloads, and malformed
    /// entries are strictly ignored.
    public func entries(now: Date = Date()) throws -> [ImportInboxEntry] {
        guard let parent = try openDirectory(create: false) else { return [] }
        defer { Darwin.close(parent) }
        _ = cleanupStaleEntries(now: now)
        return try readSealedEntries(in: parent)
    }

    private func readSealedEntries(in parent: Int32) throws -> [ImportInboxEntry] {
        let decoder = makeDecoder()
        return try Self.names(in: parent).compactMap { name -> ImportInboxEntry? in
            guard !name.hasPrefix("."),
                  let id = UUID(uuidString: name),
                  id.uuidString == name,
                  let childFD = try? Self.openChildDirectory(name, in: parent)
            else {
                return nil
            }
            defer { Darwin.close(childFD) }

            guard let metaBytes = try? Self.readLimited(name: "entry.json", in: childFD, limit: Self.maximumMetadataByteCount),
                  let entry = try? decoder.decode(ImportInboxEntry.self, from: metaBytes),
                  entry.id == id,
                  entry.sealed,
                  entry.kind == kind,
                  (0...kind.maxByteCount).contains(entry.byteCount),
                  entry.sha256.count == 64
            else {
                return nil
            }

            // Ensure the payload exists and is a regular file (never a symlink or FIFO).
            var payloadStat = stat()
            guard Darwin.fstatat(childFD, kind.payloadFilename, &payloadStat, AT_SYMLINK_NOFOLLOW) == 0,
                  (payloadStat.st_mode & S_IFMT) == S_IFREG
            else {
                return nil
            }
            return entry
        }.sorted {
            if $0.created != $1.created { return $0.created < $1.created }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    private func existingSealedEntry(matchingSHA256 digest: String, in parent: Int32) throws -> ImportInboxEntry? {
        let existing = try readSealedEntries(in: parent)
        return existing.first(where: { $0.sha256 == digest })
    }

    /// Reads and verifies a sealed entry's payload bytes, checking `sealed == true`,
    /// regular-file descriptor, byte count, format validation, and SHA-256 integrity.
    public func read(_ entry: ImportInboxEntry) throws -> Data {
        guard entry.sealed else { throw ImportInboxError.unsealedEntry(entry.id) }
        guard entry.kind == kind else { throw ImportInboxError.invalidQueue }
        guard let parent = try openDirectory(create: false) else {
            throw ImportInboxError.invalidQueue
        }
        defer { Darwin.close(parent) }

        let childFD = try Self.openChildDirectory(entry.id.uuidString, in: parent)
        defer { Darwin.close(childFD) }

        // Re-verify sealed metadata on disk inside the pinned directory.
        let metaBytes = try Self.readLimited(name: "entry.json", in: childFD, limit: Self.maximumMetadataByteCount)
        let onDiskMeta = try makeDecoder().decode(ImportInboxEntry.self, from: metaBytes)
        guard onDiskMeta.sealed, onDiskMeta.id == entry.id, onDiskMeta.kind == kind else {
            throw ImportInboxError.unsealedEntry(entry.id)
        }

        let payloadBytes = try Self.readLimited(name: kind.payloadFilename, in: childFD, limit: kind.maxByteCount)
        guard payloadBytes.count == onDiskMeta.byteCount, payloadBytes.count == entry.byteCount else {
            throw ImportInboxError.byteCountMismatch(expected: entry.byteCount, actual: payloadBytes.count)
        }
        try Self.validatePayload(payloadBytes, for: kind)

        let actualDigest = Self.sha256Hex(payloadBytes)
        guard actualDigest == onDiskMeta.sha256, actualDigest == entry.sha256 else {
            throw ImportInboxError.integrityMismatch(expected: entry.sha256, actual: actualDigest)
        }
        return payloadBytes
    }

    /// Streams a sealed archive entry to a private owned destination file while verifying
    /// regular file type, ZIP magic, exact byte count, and SHA-256 digest.
    public func stageArchive(_ entry: ImportInboxEntry, to destination: URL) throws {
        guard entry.sealed else { throw ImportInboxError.unsealedEntry(entry.id) }
        guard (kind == .wallpaperArchive || kind == .inspectorArchive),
              entry.kind == kind,
              destination.isFileURL,
              let parent = try openDirectory(create: false)
        else {
            throw ImportInboxError.invalidArchive
        }
        defer { Darwin.close(parent) }

        let childFD = try Self.openChildDirectory(entry.id.uuidString, in: parent)
        defer { Darwin.close(childFD) }

        let metaBytes = try Self.readLimited(name: "entry.json", in: childFD, limit: Self.maximumMetadataByteCount)
        let onDiskMeta = try makeDecoder().decode(ImportInboxEntry.self, from: metaBytes)
        guard onDiskMeta.sealed, onDiskMeta.id == entry.id else {
            throw ImportInboxError.unsealedEntry(entry.id)
        }

        let inputFD = Darwin.openat(childFD, kind.payloadFilename, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard inputFD >= 0 else { throw Self.posixError(errno) }
        defer { Darwin.close(inputFD) }

        let outputFD = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard outputFD >= 0 else { throw Self.posixError(errno) }
        defer { Darwin.close(outputFD) }

        do {
            let (copiedCount, copiedDigest) = try Self.copyAndHashArchive(
                from: inputFD,
                to: outputFD,
                limit: kind.maxByteCount
            )
            guard copiedCount == entry.byteCount, copiedCount == onDiskMeta.byteCount else {
                throw ImportInboxError.byteCountMismatch(expected: entry.byteCount, actual: copiedCount)
            }
            guard copiedDigest == entry.sha256, copiedDigest == onDiskMeta.sha256 else {
                throw ImportInboxError.integrityMismatch(expected: entry.sha256, actual: copiedDigest)
            }
        } catch {
            _ = Darwin.unlink(destination.path)
            throw error
        }
    }

    // MARK: - Acknowledge, Quarantine, Housekeeping

    public func acknowledge(_ entry: ImportInboxEntry) throws {
        guard let parent = try openDirectory(create: false) else {
            throw ImportInboxError.invalidQueue
        }
        defer { Darwin.close(parent) }
        try Self.removeDirectory(entry.id.uuidString, in: parent)
    }

    public func reject(_ entry: ImportInboxEntry) {
        guard let parent = try? openDirectory(create: false) else { return }
        defer { Darwin.close(parent) }
        guard let child = try? Self.openChildDirectory(entry.id.uuidString, in: parent) else { return }
        defer { Darwin.close(child) }
        if Darwin.renameat(parent, entry.id.uuidString, parent, "." + entry.id.uuidString + ".rejected") == 0 {
            _ = Darwin.futimens(child, nil)
        }
    }

    /// Retains entries on transient retryable errors; quarantines permanently bad entries.
    @discardableResult
    public func reject(_ entry: ImportInboxEntry, after error: Error) -> Bool {
        guard !ImportInboxError.canRetry(error) else { return false }
        reject(entry)
        return true
    }

    @discardableResult
    public func cleanupStaleEntries(now: Date = Date()) -> Int {
        guard let parent = try? openDirectory(create: false) else { return 0 }
        defer { Darwin.close(parent) }
        guard let entries = try? Self.names(in: parent) else { return 0 }

        var removed = 0
        for name in entries {
            guard removed < 32, let retention = Self.retentionInterval(forHiddenName: name) else { continue }
            let child = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard child >= 0 else { continue }
            defer { Darwin.close(child) }

            var info = stat()
            guard Darwin.fstat(child, &info) == 0,
                  now.timeIntervalSince1970 - Double(info.st_mtimespec.tv_sec) >= retention
            else {
                continue
            }

            let lease = Darwin.openat(
                child,
                Self.lockFilename,
                O_RDWR | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC,
                mode_t(0o600)
            )
            guard lease >= 0 else { continue }
            defer { Darwin.close(lease) }

            var lockInfo = stat()
            // Unqualified: `Darwin.flock` resolves to `struct flock`, not `flock(2)`.
            guard Darwin.fstat(lease, &lockInfo) == 0,
                  (lockInfo.st_mode & S_IFMT) == S_IFREG,
                  flock(lease, LOCK_EX | LOCK_NB) == 0
            else {
                continue
            }

            var current = stat()
            guard Darwin.fstatat(parent, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
                  current.st_dev == info.st_dev,
                  current.st_ino == info.st_ino
            else {
                continue
            }

            do {
                try Self.removeContents(in: child)
                if Darwin.unlinkat(parent, name, AT_REMOVEDIR) == 0 {
                    removed += 1
                }
            } catch {
                continue
            }
        }
        return removed
    }

    // MARK: - Low-level Descriptor Helpers

    private func openDirectory(create: Bool) throws -> Int32? {
        if create {
            try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        }
        var descriptor = container.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        if descriptor < 0 {
            if !create && errno == ENOENT { return nil }
            throw Self.posixError(errno)
        }
        var components = ["Osmium", "ShareInbox", namespace]
        if let sub = kind.subdirectoryName {
            components.append(sub)
        }
        do {
            for component in components {
                if create && Darwin.mkdirat(descriptor, component, 0o700) != 0 && errno != EEXIST {
                    throw Self.posixError(errno)
                }
                let next: Int32
                do {
                    next = try Self.openChildDirectory(component, in: descriptor)
                } catch let err as ImportInboxError {
                    if !create, case .ioFailed(let code, _) = err, code == Int(ENOENT) {
                        Darwin.close(descriptor)
                        return nil
                    }
                    throw err
                }
                Darwin.close(descriptor)
                descriptor = next
            }
            return descriptor
        } catch {
            Darwin.close(descriptor)
            throw error
        }
    }

    private static func openChildDirectory(_ name: String, in parent: Int32) throws -> Int32 {
        let fd = Darwin.openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw posixError(errno) }
        return fd
    }

    private static func acquireWriterLock(in directory: Int32) throws -> Int32 {
        let fd = Darwin.openat(
            directory,
            lockFilename,
            O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else { throw posixError(errno) }
        // Unqualified on purpose: `Darwin.flock` is `struct flock`, not `flock(2)`.
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            let err = posixError(errno)
            Darwin.close(fd)
            throw err
        }
        return fd
    }

    private static func readLimited(url: URL, limit: Int) throws -> Data {
        let fd = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        return try readLimited(descriptor: fd, limit: limit)
    }

    private static func readLimited(name: String, in directory: Int32, limit: Int) throws -> Data {
        let fd = Darwin.openat(directory, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        return try readLimited(descriptor: fd, limit: limit)
    }

    private static func readLimited(descriptor: Int32, limit: Int) throws -> Data {
        guard descriptor >= 0 else { throw posixError(errno) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }

        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else { throw posixError(errno) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw ImportInboxError.specialFileRejected }

        var data = Data()
        while true {
            let maxChunk = min(64 * 1024, limit - data.count + 1)
            let part = try handle.read(upToCount: maxChunk) ?? Data()
            if part.isEmpty { return data }
            guard part.count <= limit - data.count else {
                throw ImportInboxError.payloadTooLarge(limit: limit)
            }
            data.append(part)
        }
    }

    private static func writeAndSync(_ data: Data, named name: String, in directory: Int32) throws {
        let fd = Darwin.openat(
            directory,
            name,
            O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
            mode_t(0o600)
        )
        guard fd >= 0 else { throw posixError(errno) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        guard Darwin.fsync(fd) == 0 else { throw posixError(errno) }
    }

    private static func copyAndHashArchive(
        from inputFD: Int32,
        to outputFD: Int32,
        limit: Int,
        checkCancellation: () throws -> Void = { try Task.checkCancellation() }
    ) throws -> (count: Int, sha256: String) {
        var before = stat()
        guard Darwin.fstat(inputFD, &before) == 0 else { throw posixError(errno) }
        guard (before.st_mode & S_IFMT) == S_IFREG else { throw ImportInboxError.specialFileRejected }
        guard before.st_size >= 4, before.st_size <= limit else { throw ImportInboxError.invalidArchive }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var total = 0

        while true {
            try checkCancellation()
            let n = Darwin.read(inputFD, &buffer, buffer.count)
            if n < 0 && errno == EINTR { continue }
            guard n >= 0 else { throw posixError(errno) }
            if n == 0 { break }
            guard n <= limit - total else { throw ImportInboxError.payloadTooLarge(limit: limit) }
            if total == 0 {
                guard n >= 4,
                      buffer[0] == 0x50,
                      buffer[1] == 0x4b,
                      (buffer[2] == 3 && buffer[3] == 4) || (buffer[2] == 5 && buffer[3] == 6)
                else {
                    throw ImportInboxError.invalidArchive
                }
            }
            hasher.update(data: buffer[0..<n])
            try buffer.withUnsafeBytes { raw in
                var offset = 0
                while offset < n {
                    let written = Darwin.write(outputFD, raw.baseAddress!.advanced(by: offset), n - offset)
                    if written < 0 && errno == EINTR { continue }
                    guard written > 0 else { throw posixError(errno) }
                    offset += written
                }
            }
            total += n
        }

        var after = stat()
        guard Darwin.fstat(inputFD, &after) == 0,
              total == before.st_size,
              after.st_size == before.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec
        else {
            throw ImportInboxError.invalidArchive
        }
        guard Darwin.fsync(outputFD) == 0 else { throw posixError(errno) }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        return (total, digest)
    }

    private static func names(in directory: Int32) throws -> [String] {
        let duplicate = Darwin.dup(directory)
        guard duplicate >= 0 else { throw posixError(errno) }
        guard let stream = Darwin.fdopendir(duplicate) else {
            let err = posixError(errno)
            Darwin.close(duplicate)
            throw err
        }
        defer { Darwin.closedir(stream) }
        Darwin.rewinddir(stream)
        var result: [String] = []
        errno = 0
        while let entry = Darwin.readdir(stream) {
            let capacity = MemoryLayout.size(ofValue: entry.pointee.d_name)
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: capacity) {
                    String(cString: $0)
                }
            }
            if name != "." && name != ".." {
                result.append(name)
            }
            errno = 0
        }
        guard errno == 0 else { throw posixError(errno) }
        return result
    }

    private static func removeDirectory(_ name: String, in parent: Int32, depth: Int = 0) throws {
        guard depth < 64 else { throw ImportInboxError.invalidQueue }
        let dirFD = try openChildDirectory(name, in: parent)
        defer { Darwin.close(dirFD) }
        try removeContents(in: dirFD, depth: depth)
        guard Darwin.unlinkat(parent, name, AT_REMOVEDIR) == 0 else {
            throw posixError(errno)
        }
    }

    private static func removeContents(in directory: Int32, depth: Int = 0) throws {
        guard depth < 64 else { throw ImportInboxError.invalidQueue }
        for name in try names(in: directory) {
            var info = stat()
            guard Darwin.fstatat(directory, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
                throw posixError(errno)
            }
            if (info.st_mode & S_IFMT) == S_IFDIR {
                try removeDirectory(name, in: directory, depth: depth + 1)
            } else if Darwin.unlinkat(directory, name, 0) != 0 {
                throw posixError(errno)
            }
        }
    }

    private static func retentionInterval(forHiddenName name: String) -> TimeInterval? {
        guard name.hasPrefix(".") else { return nil }
        let suffix: String
        let retention: TimeInterval
        if name.hasSuffix(".pending") {
            suffix = ".pending"
            retention = pendingRetentionSeconds
        } else if name.hasSuffix(".rejected") {
            suffix = ".rejected"
            retention = rejectedRetentionSeconds
        } else {
            return nil
        }
        let identifier = String(name.dropFirst().dropLast(suffix.count))
        guard let uuid = UUID(uuidString: identifier), uuid.uuidString == identifier else { return nil }
        return retention
    }

    private static func displayName(_ raw: String, fallback: String) -> String {
        let leaf = (raw as NSString).lastPathComponent.filter { char in
            !char.isNewline && !char.unicodeScalars.contains { $0.value < 32 || $0.value == 127 }
        }
        var result = ""
        var byteCount = 0
        for ch in leaf.prefix(200) {
            let count = String(ch).utf8.count
            guard count <= 1024 - byteCount else { break }
            result.append(ch)
            byteCount += count
        }
        return result.isEmpty ? fallback : result
    }

    private static func posixError(_ code: Int32) -> ImportInboxError {
        let retryCodes: Set<Int32> = [EACCES, EPERM, EBUSY, EAGAIN, EINTR, EMFILE, ENFILE, ETIMEDOUT]
        return .ioFailed(code: Int(code), retryable: retryCodes.contains(code))
    }

    private func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    private func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}

// MARK: - Multi-Container Ordered Import Queue (Adapted from SharedImportQueue.swift)

public enum ImportQueue {
    public struct Item: Sendable {
        public let inbox: ImportInbox
        public let entry: ImportInboxEntry

        public init(inbox: ImportInbox, entry: ImportInboxEntry) {
            self.inbox = inbox
            self.entry = entry
        }
    }

    /// Snapshots sealed entries across all provided containers, isolating damaged containers
    /// and deduplicating identical payloads by `(kind, sha256)`.
    public static func snapshot(in inboxes: [ImportInbox], now: Date = Date()) throws -> [Item] {
        var collected: [Item] = []
        var firstError: Error?

        for inbox in inboxes {
            do {
                let entries = try inbox.entries(now: now)
                collected.append(contentsOf: entries.map { Item(inbox: inbox, entry: $0) })
            } catch {
                if firstError == nil { firstError = error }
            }
        }

        if collected.isEmpty, let firstError {
            throw firstError
        }

        let sorted = collected.sorted {
            if $0.entry.created != $1.entry.created { return $0.entry.created < $1.entry.created }
            if $0.entry.id != $1.entry.id { return $0.entry.id.uuidString < $1.entry.id.uuidString }
            return $0.inbox.directory.path < $1.inbox.directory.path
        }

        var seenKeys: Set<String> = []
        var deduplicated: [Item] = []
        for item in sorted {
            let dedupKey = "\(item.entry.kind.rawValue):\(item.entry.sha256)"
            if seenKeys.insert(dedupKey).inserted {
                deduplicated.append(item)
            }
        }
        return deduplicated
    }

    public static func next<Offer: Sendable>(
        in snapshot: [Item],
        prepare: (ImportInbox, ImportInboxEntry) async -> ImportPreparation<Offer>
    ) async -> ImportQueueSelection<Offer> {
        var lastRejection: String?
        for item in snapshot {
            switch await prepare(item.inbox, item.entry) {
            case .ready(let offer):
                return .ready(offer)
            case .rejected(let message):
                lastRejection = message
            case .deferred(let message):
                return .deferred(message)
            }
        }
        return .empty(lastRejection: lastRejection)
    }
}
