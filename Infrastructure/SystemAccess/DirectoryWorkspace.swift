import Darwin
import Foundation

actor DirectoryWorkspace: AccessLease {
    nonisolated let workspaceRootURL: URL
    nonisolated let route: AccessRoute
    private let actions: Set<AccessAction>
    private let deadline: ContinuousClock.Instant
    private var grant: DirectoryGrant?
    private var expiry: Task<Void, Never>?
    private var ended: SystemAccessError?
    private(set) var capabilities = Dictionary(
        uniqueKeysWithValues: AccessAction.allCases.map { ($0, AccessCapability.unknown) }
    )

    init(grant: DirectoryGrant, actions: Set<AccessAction>, lifetime: Duration) {
        self.workspaceRootURL = grant.root
        self.route = grant.source
        self.grant = grant
        self.actions = actions
        self.deadline = ContinuousClock.now.advanced(by: lifetime)
    }

    func scheduleExpiry() {
        // The timer holds the lease weakly: a lease dropped without close() is released by
        // DirectoryGrant.deinit, and the timer then has nothing left to expire.
        expiry = Task { [weak self, deadline] in
            do { try await Task.sleep(until: deadline, clock: .continuous) }
            catch { return }
            await self?.finish(.expired)
        }
    }

    deinit { expiry?.cancel() }

    func close() { finish(.closed) }

    func childLease(directory: [String]) throws -> any AccessLease {
        if ContinuousClock.now >= deadline { finish(.expired) }
        guard let grant else { throw ended ?? SystemAccessError.closed }
        guard grant.retain() else { throw SystemAccessError.closed }
        do {
            let child = try DirectoryGrant(parent: grant, directory: directory)
            let remaining = ContinuousClock.now.duration(to: deadline)
            let lease = DirectoryWorkspace(
                grant: child, actions: actions,
                lifetime: max(remaining, .seconds(1)))
            Task { await lease.scheduleExpiry() }
            return lease
        } catch {
            grant.release()
            throw error
        }
    }

    var isEnded: Bool {
        if ContinuousClock.now >= deadline { finish(.expired) }
        return grant == nil
    }

    /// Ends the lease exactly once: the expiry timer stops, the descriptor closes, the
    /// security-scoped resource is stopped and the sandbox extension is released. A lease
    /// dropped without `close()` takes the same path through `DirectoryGrant.deinit`.
    private func finish(_ reason: SystemAccessError) {
        guard let grant else { return }
        expiry?.cancel()
        expiry = nil
        self.grant = nil
        ended = reason
        capabilities = capabilities.mapValues { _ in .unknown }
        grant.release()
    }

    private func perform<T>(_ action: AccessAction, _ operation: (Int32) throws -> T) throws -> T {
        if ContinuousClock.now >= deadline { finish(.expired) }
        guard let grant else { throw ended ?? SystemAccessError.closed }
        guard actions.contains(action) else { throw SystemAccessError.permissionDenied }
        do {
            let result = try operation(grant.fd)
            capabilities[action] = .verified
            return result
        } catch SystemAccessError.permissionDenied {
            capabilities[action] = .denied
            throw SystemAccessError.permissionDenied
        }
    }

    nonisolated func validateRelativePath(_ relativePath: String) throws -> URL {
        try DirectoryGrant.validate(relativePath)
        return workspaceRootURL.appendingPathComponent(relativePath, isDirectory: false)
    }

    /// Runs `operation` with an independent descriptor for the grant
    /// directory, off the actor executor: a recursive scan/purge must
    /// neither block the lease actor for its whole walk nor run under
    /// a read action when it deletes. The action is checked against
    /// the lease before the descriptor is handed out (clean passes
    /// `.delete`, scan passes `.list`), the grant is retained for the
    /// operation's duration so the covering extension outlives it.
    /// The descriptor is `openat(fd, ".")`, NOT a dup: a dup shares
    /// the open file description and its directory seek offset, so a
    /// scan that readdir'd to EOF would leave the grant (and every
    /// later dup) at EOF — the next scan/purge would read nothing
    /// and report a fake zero. The closure must not retain the fd.
    ///
    /// Capability: success alone verifies nothing — an operation
    /// can return normally while every unlink failed with EACCES,
    /// or a list walk was cancelled / hit inaccessible entries.
    /// Callers pass `capabilityVerified` reporting whether the
    /// result actually proves the action (complete, uncancelled,
    /// nothing inaccessible); the default verifies nothing.
    func withRootFD<T: Sendable>(
        for action: AccessAction = .list,
        capabilityVerified: @escaping @Sendable (T) -> Bool = { _ in false },
        _ operation: @escaping @Sendable (Int32) throws -> T
    ) async throws -> T {
        if ContinuousClock.now >= deadline { finish(.expired) }
        guard let grant else { throw ended ?? SystemAccessError.closed }
        guard actions.contains(action) else {
            capabilities[action] = .denied
            throw SystemAccessError.permissionDenied
        }
        guard grant.retain() else { throw SystemAccessError.closed }
        let rootFD = ".".withCString {
            Darwin.openat(
                grant.fd, $0,
                O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard rootFD >= 0 else {
            let code = errno
            grant.release()
            throw SystemAccessError.system(code)
        }
        let task = Task.detached(priority: .userInitiated) {
            defer {
                Darwin.close(rootFD)
                grant.release()
            }
            try Task.checkCancellation()
            return try operation(rootFD)
        }
        do {
            let result = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
            // The lease may have ended while the operation ran
            // off-actor; do not resurrect a capability on it.
            if self.grant != nil, capabilityVerified(result) {
                capabilities[action] = .verified
            }
            return result
        } catch SystemAccessError.permissionDenied {
            if self.grant != nil { capabilities[action] = .denied }
            throw SystemAccessError.permissionDenied
        }
    }

    /// fstat identity of the leased directory itself. Identity
    /// only: a successful fstat proves nothing about listing, so
    /// this must not mark `.list` verified the way `perform`
    /// would — the action is checked, the capability is not
    /// promoted.
    func rootIdentity() throws -> PosixStat {
        if ContinuousClock.now >= deadline { finish(.expired) }
        guard let grant else { throw ended ?? SystemAccessError.closed }
        guard actions.contains(.list) else {
            throw SystemAccessError.permissionDenied
        }
        switch PosixStat.fstat(fd: grant.fd) {
        case .success(let st): return st
        case .failure(let err): throw err
        }
    }

    func list() throws -> [AccessEntry] {
        try perform(.list) { fd in
            guard let stream = osmListDirectory(fd) else { throw SystemAccessError.system() }
            defer { closedir(stream) }
            var entries: [AccessEntry] = []
            while let raw = osmNextEntry(stream) {
                try Task.checkCancellation()
                guard let name = String(validatingCString: raw) else { throw SystemAccessError.invalidPath }
                if name == "." || name == ".." || name.hasPrefix(".osmium-stage-") { continue }
                var info = stat()
                let kind = osmEntryKind(fd, raw, &info)
                guard kind >= 0 else { throw SystemAccessError.system() }
                guard kind != 0 else { continue }
                let time = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1e9
                let file = WorkspaceFileEntry(relativePath: name, bytes: info.st_size,
                                              modifiedAt: Date(timeIntervalSince1970: time))
                entries.append(AccessEntry(file: file, isDirectory: kind == 2))
            }
            guard errno == 0 else { throw SystemAccessError.system() }
            return entries.sorted { $0.file.relativePath < $1.file.relativePath }
        }
    }

    func listValidationFiles() throws -> [WorkspaceFileEntry] {
        try list().filter { !$0.isDirectory && !$0.file.relativePath.hasPrefix(".") }
            .map(\.file).sorted { $0.modifiedAt > $1.modifiedAt }
    }

    private func contents(_ fd: Int32, _ name: String) throws -> Data {
        let file = osmOpenRegular(fd, name)
        guard file >= 0 else { throw SystemAccessError.system() }
        defer { Darwin.close(file) }
        var result = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = buffer.withUnsafeMutableBytes { Darwin.read(file, $0.baseAddress, $0.count) }
            if count == 0 { return result }
            if count < 0 {
                if errno == EINTR { continue }
                throw SystemAccessError.system()
            }
            result.append(contentsOf: buffer.prefix(count))
        }
    }

    /// Creates one directory inside the leased directory. The name goes
    /// through the same validation as every other child name, and creation
    /// is gated on the write action the lease was acquired with.
    func createDirectory(name: String) throws {
        try DirectoryGrant.validate(name)
        try perform(.write) { fd in
            guard mkdirat(fd, name, 0o755) == 0 else {
                if errno == EEXIST { throw SystemAccessError.alreadyExists }
                throw SystemAccessError.system()
            }
        }
    }

    func read(_ name: String) throws -> Data {
        try DirectoryGrant.validate(name)
        return try perform(.read) { try contents($0, name) }
    }

    /// Bounded read: nil when the file exceeds `maxBytes`,
    /// checked while reading — a stat-then-read size check is
    /// not a bound if the file grows or is swapped between
    /// the two (stage 29, container metadata / create
    /// readback). Cancellation is checked per chunk.
    func readCapped(_ name: String, maxBytes: Int) throws -> Data? {
        try DirectoryGrant.validate(name)
        return try perform(.read) { fd in
            let file = osmOpenRegular(fd, name)
            guard file >= 0 else { throw SystemAccessError.system() }
            defer { Darwin.close(file) }
            var result = Data()
            var buffer = [UInt8](repeating: 0, count: 65536)
            while true {
                try Task.checkCancellation()
                let count = buffer.withUnsafeMutableBytes {
                    Darwin.read(file, $0.baseAddress, $0.count)
                }
                if count == 0 { return result }
                if count < 0 {
                    if errno == EINTR { continue }
                    throw SystemAccessError.system()
                }
                if result.count + count > maxBytes { return nil }
                result.append(contentsOf: buffer.prefix(count))
            }
        }
    }

    func readFileData(relativePath: String) throws -> Data? {
        do { return try read(relativePath) }
        catch SystemAccessError.missing { return nil }
    }

    func snapshot(relativePath: String) throws -> FileSnapshot {
        guard let data = try readFileData(relativePath: relativePath) else { return .absent }
        return FileSnapshot(existed: true, sha256: TextDiffEngine.sha256Hex(data), bytes: Int64(data.count))
    }

    private static func stageName(_ id: UUID) -> String { ".osmium-stage-" + id.uuidString }

    private func checkStage(_ name: String) throws {
        guard let id = UUID(uuidString: String(name.suffix(36))), name == Self.stageName(id)
        else { throw SystemAccessError.invalidPath }
    }

    func writeStagedFile(data: Data, transactionID: UUID) throws -> String {
        try perform(.write) { fd in
            let name = Self.stageName(UUID())
            let file = osmCreateStage(fd, name)
            guard file >= 0 else { throw SystemAccessError.system() }
            do {
                try data.withUnsafeBytes { bytes in
                    guard let base = bytes.baseAddress else { return }
                    var offset = 0
                    while offset < bytes.count {
                        let n = Darwin.write(file, base.advanced(by: offset), min(65536, bytes.count - offset))
                        if n < 0 && errno == EINTR { continue }
                        guard n > 0 else { throw SystemAccessError.system(n == 0 ? EIO : errno) }
                        offset += n
                    }
                }
                guard fsync(file) == 0 else { throw SystemAccessError.system() }
            } catch {
                Darwin.close(file)
                unlinkat(fd, name, 0)
                throw error
            }
            guard Darwin.close(file) == 0 else {
                let error = SystemAccessError.system()
                unlinkat(fd, name, 0)
                throw error
            }
            return name
        }
    }

    func verifyStagedFile(stagedRelativePath: String) throws -> (sha256: String, bytes: Int64) {
        try checkStage(stagedRelativePath)
        return try perform(.read) { fd in
            let data = try contents(fd, stagedRelativePath)
            return (TextDiffEngine.sha256Hex(data), Int64(data.count))
        }
    }

    private func checkRegular(_ fd: Int32, _ name: String, allowMissing: Bool) throws {
        var info = stat()
        let kind = osmEntryKind(fd, name, &info)
        if kind < 0 {
            if allowMissing && errno == ENOENT { return }
            throw SystemAccessError.system()
        }
        guard kind == 1 else { throw SystemAccessError.invalidPath }
    }

    func atomicReplace(stagedRelativePath: String, targetRelativePath: String) throws {
        try checkStage(stagedRelativePath)
        try DirectoryGrant.validate(targetRelativePath)
        guard actions.contains(.write) else { throw SystemAccessError.permissionDenied }
        try perform(.replace) { fd in
            try checkRegular(fd, stagedRelativePath, allowMissing: false)
            try checkRegular(fd, targetRelativePath, allowMissing: true)
            guard renameat(fd, stagedRelativePath, fd, targetRelativePath) == 0
            else { throw SystemAccessError.system() }
        }
    }

    func atomicCreateExclusive(stagedRelativePath: String, targetRelativePath: String) throws {
        try checkStage(stagedRelativePath)
        try DirectoryGrant.validate(targetRelativePath)
        guard actions.contains(.write) else { throw SystemAccessError.permissionDenied }
        try perform(.replace) { fd in
            try checkRegular(fd, stagedRelativePath, allowMissing: false)
            // linkat fails with EEXIST when the target appeared meanwhile,
            // unlike renameat which would silently replace it.
            guard linkat(fd, stagedRelativePath, fd, targetRelativePath, 0) == 0 else {
                if errno == EEXIST { throw SystemAccessError.alreadyExists }
                throw SystemAccessError.system()
            }
            // The target now names the staged inode; dropping the staging
            // name is cleanup, and a failure there must not report the
            // create itself as failed.
            _ = unlinkat(fd, stagedRelativePath, 0)
        }
    }

    func removeTargetFile(relativePath: String) throws {
        try DirectoryGrant.validate(relativePath)
        do {
            try perform(.delete) { fd in
                try checkRegular(fd, relativePath, allowMissing: false)
                guard unlinkat(fd, relativePath, 0) == 0 else { throw SystemAccessError.system() }
            }
        } catch SystemAccessError.missing { return }
    }

    func removeStagedFile(stagedRelativePath: String) {
        guard (try? checkStage(stagedRelativePath)) != nil, actions.contains(.write),
              let grant, ContinuousClock.now < deadline else { return }
        unlinkat(grant.fd, stagedRelativePath, 0)
    }
}
