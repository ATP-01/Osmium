import Darwin
import Dispatch
import Foundation

extension SystemAccessError {
    static func system(_ code: Int32 = errno) -> Self {
        switch code {
        case EACCES, EPERM: .permissionDenied
        case ENOENT: .missing
        case ENOSPC, EDQUOT: .noSpace
        case ELOOP, ENOTDIR, EINVAL: .invalidPath
        case ETIMEDOUT: .timedOut
        default: .posix(code)
        }
    }
}

extension AccessRoute {
    /// Route index shared with `OSMSystemAccessBridge`.
    var bridgeIndex: Int {
        switch self {
        case .auto: 0
        case .hotd0g: 1
        case .worseQuery: 2
        case .containerManager: 3
        case .appGroup, .selectedDirectory: -1
        }
    }

    init?(bridgeIndex: Int) {
        switch bridgeIndex {
        case 0: self = .auto
        case 1: self = .hotd0g
        case 2: self = .worseQuery
        case 3: self = .containerManager
        default: return nil
        }
    }

    /// Only these routes can answer a system target. An App Group container or a
    /// document-picker directory is served by the sandbox itself and must never be
    /// answered by a system route, nor the other way round.
    var isSystemRoute: Bool {
        switch self {
        case .auto, .hotd0g, .worseQuery, .containerManager: true
        case .appGroup, .selectedDirectory: false
        }
    }
}

extension AccessTarget {
    /// System targets are only reachable through a consumed sandbox extension.
    var requiresSandboxExtension: Bool {
        switch self {
        case .systemGroup, .privateDirectory, .passes: true
        case .appGroup, .selectedDirectory: false
        }
    }
}

/// One consumed sandbox extension. The bridge reports which route actually produced it.
struct SandboxExtension: Sendable, Equatable {
    let handle: Int64
    let route: AccessRoute
}

/// The bridge blocks on XPC replies and container-manager queries, so acquisitions never
/// run on the Swift concurrency pool. The queue is immutable after creation.
private nonisolated(unsafe) let acquisitionQueue = DispatchQueue(
    label: "me.atp12138.osmium.system-access", qos: .userInitiated
)

/// Global single-flight gate around every daemon acquisition.
///
/// Device evidence 2026-12-26 (0.3.0): Home banner probe, Files location
/// probes and each feature page acquired concurrently; the serial
/// `acquisitionQueue` queued them while their 8-12s timeouts were already
/// running, so callers timed out in queue yet the queued bridge calls
/// still executed afterwards — 1,250 grants in one session, handles
/// piling up, VoiceShortcuts answering code -2 under load and probe
/// verdicts flip-flopping. The gate makes acquisition truly one at a
/// time across all callers, and the caller's timeout only starts once
/// the slot is held. Waiters are cancellable without disturbing the
/// in-flight acquisition.
actor AcquireGate {
    static let shared = AcquireGate()

    private var busy = false
    private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, any Error>)] = []

    /// Test seam: how many callers are queued behind the slot.
    var waiterCount: Int { waiters.count }

    func acquire(timeout: Duration = .seconds(20)) async throws {
        if !busy {
            busy = true
            return
        }
        let id = UUID()
        // Waiters get a deadline too: a zombie bridge call holding the
        // slot must not queue later callers (and their UI) forever, and
        // a nested acquire self-deadlocks into a timedOut, not a hang.
        let timer = Task {
            try? await Task.sleep(for: timeout, clock: .continuous)
            if !Task.isCancelled {
                await self.cancelWaiter(id, error: SystemAccessError.timedOut)
            }
        }
        defer { timer.cancel() }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
                (continuation: CheckedContinuation<Void, any Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                } else {
                    waiters.append((id, continuation))
                }
            }
        } onCancel: {
            Task { await self.cancelWaiter(id, error: CancellationError()) }
        }
    }

    private func cancelWaiter(_ id: UUID, error: any Error) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: error)
    }

    func release() {
        if waiters.isEmpty {
            busy = false
        } else {
            // Slot ownership transfers; `busy` stays true.
            waiters.removeFirst().continuation.resume()
        }
    }

    func withSlot<T: Sendable>(timeout: Duration = .seconds(20), _ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire(timeout: timeout)
        if Task.isCancelled {
            release()
            throw CancellationError()
        }
        do {
            let value = try await operation()
            release()
            return value
        } catch {
            release()
            throw error
        }
    }
}

/// Cache of consumed ancestor grants, keyed by resolved path.
///
/// A sandbox extension consumed for an ancestor root covers its whole
/// subtree, so a later acquire of the same root (or a directory under
/// it, walked descriptor-by-descriptor) needs no new daemon call: the
/// child grant reopens the cached descriptor and retains the parent.
/// Entries expire after ten minutes and the cache is capped, so held
/// handles stay bounded instead of accumulating per probe/page.
final class AncestorGrantCache: @unchecked Sendable {
    static let shared = AncestorGrantCache()

    private struct Entry {
        let grant: DirectoryGrant
        let route: AccessRoute
        let expiresAt: ContinuousClock.Instant
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    /// Short negative cache (upstream WQFiles discipline): a path the
    /// daemon just refused is not re-asked for a few seconds, so probe
    /// rounds cannot hammer a refusing daemon.
    private var failures: [String: (error: SystemAccessError, expiresAt: ContinuousClock.Instant)] = [:]
    private var mgStrikes: [String: ContinuousClock.Instant] = [:]
    private let capacity: Int
    private let ttl: Duration
    /// Bumped on removeAll (route switch): in-flight acquires from the
    /// old route must not refill the cleared cache.
    private var generation = 0

    var currentGeneration: Int { lock.lock(); defer { lock.unlock() }; return generation }

    // Capacity 16 (audit A6): home roots + Containers parent
    // + CrashReporter alone filled 8, evicting live roots and
    // re-asking the daemon.
    init(capacity: Int = 16, ttl: Duration = .seconds(600)) {
        self.capacity = capacity
        self.ttl = ttl
    }

    /// Returns a retained grant for `path` when a live entry covers the
    /// requested route (`.auto` accepts whichever route produced it).
    /// The caller owns the retain and must `release()` it exactly once
    /// (directly, or by handing it to a child grant).
    func retainedGrant(for path: String, route: AccessRoute) -> DirectoryGrant? {
        lock.lock()
        let pruned = pruneExpiredLocked()
        guard let entry = entries[path],
              route == .auto || route == entry.route,
              entry.grant.retain()
        else {
            lock.unlock()
            pruned.forEach { $0.release() }
            return nil
        }
        lock.unlock()
        pruned.forEach { $0.release() }
        return entry.grant
    }

    /// Ancestor-coverage lookup: longest cached root that is `path`
    /// itself or an ancestor of it, with the relative components to
    /// walk descriptor-by-descriptor from that root.
    func retainedGrantCovering(
        path: String, route: AccessRoute
    ) -> (grant: DirectoryGrant, relative: [String], key: String)? {
        lock.lock()
        let pruned = pruneExpiredLocked()
        let candidates = entries
            .filter { key, entry in
                (route == .auto || route == entry.route)
                    && (path == key || path.hasPrefix(key + "/"))
            }
            .sorted { $0.key.count > $1.key.count }
        for (key, entry) in candidates where entry.grant.retain() {
            lock.unlock()
            pruned.forEach { $0.release() }
            let relative = path == key
                ? []
                : path.dropFirst(key.count + 1).split(separator: "/").map(String.init)
            return (entry.grant, relative, key)
        }
        lock.unlock()
        pruned.forEach { $0.release() }
        return nil
    }

    /// Non-retaining coverage peek (Gemini R2 P3-2): the
    /// app-root provider asks whether a root acquire would
    /// be cache-served before deciding a transient parent
    /// failure stops the round.
    func hasGrantCovering(path: String, route: AccessRoute) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ContinuousClock.now
        return entries.contains { key, entry in
            entry.expiresAt > now
                && (route == .auto || route == entry.route)
                && (path == key || path.hasPrefix(key + "/"))
        }
    }

    func negativeError(for path: String, route: AccessRoute) -> SystemAccessError? {
        lock.lock()
        defer { lock.unlock() }
        // Route is not part of the key: route switches clear the cache,
        // and .auto vs manual spelling of the same refusal must not
        // re-hammer the daemon.
        _ = route
        let key = path
        guard let failure = failures[key] else { return nil }
        if failure.expiresAt <= ContinuousClock.now {
            failures.removeValue(forKey: key)
            return nil
        }
        return failure.error
    }

    func storeFailure(_ error: SystemAccessError, for path: String, route: AccessRoute,
                      generation expected: Int? = nil) {
        _ = route
        // Deadline aborts prove nothing about the daemon; caching
        // them turns transient load into a fast-fail verdict. The
        // bridge appends the deadline marker to every route's
        // failure reason when the caller deadline was exceeded
        // (auto/worse_query/MG otherwise lose it), so this match is
        // reliable, not a guess at daemon wording.
        if case .acquisitionFailed(_, _, let reason) = error,
           reason.localizedCaseInsensitiveContains("deadline") { return }
        lock.lock()
        if let expected, expected != generation { lock.unlock(); return }
        // MG race: first failure may be retried once immediately;
        // second failure inside the window negative-caches, so force
        // reprobes cannot re-run the full race unbounded.
        if path.contains("mobilegestaltcache") {
            if let strike = mgStrikes[path], strike > ContinuousClock.now {
                mgStrikes.removeValue(forKey: path)
            } else {
                mgStrikes[path] = ContinuousClock.now.advanced(by: .seconds(5))
                lock.unlock()
                return
            }
        }
        if failures.count > 64 {
            let now = ContinuousClock.now
            failures = failures.filter { $0.value.expiresAt > now }
            if failures.count > 64 { failures.removeAll() }
        }
        failures[path] = (
            error, ContinuousClock.now.advanced(by: .seconds(5)))
        lock.unlock()
    }

    func store(_ grant: DirectoryGrant, for path: String, route: AccessRoute,
               generation expected: Int? = nil) {
        lock.lock()
        if let expected, expected != generation { lock.unlock(); return }
        let pruned = pruneExpiredLocked()
        let replaced = entries[path]?.grant
        guard grant.retain() else { lock.unlock(); pruned.forEach { $0.release() }; return }
        entries[path] = Entry(
            grant: grant, route: route,
            expiresAt: ContinuousClock.now.advanced(by: ttl)
        )
        var evicted: [DirectoryGrant] = []
        while entries.count > capacity,
              let oldest = entries.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
            evicted.append(oldest.value.grant)
            entries.removeValue(forKey: oldest.key)
        }
        lock.unlock()
        pruned.forEach { $0.release() }
        replaced?.release()
        for grant in evicted { grant.release() }
    }

    /// Drops one entry (dead extension): next acquire re-asks daemon.
    func evict(path: String, generation expected: Int? = nil) {
        lock.lock()
        if let expected, expected != generation { lock.unlock(); return }
        let grant = entries.removeValue(forKey: path)?.grant
        lock.unlock()
        grant?.release()
    }

    func removeAll() {
        lock.lock()
        generation += 1
        let all = entries.values.map(\.grant)
        entries.removeAll()
        failures.removeAll()
        mgStrikes.removeAll()
        lock.unlock()
        for grant in all { grant.release() }
    }

    /// Caller must hold lock; returns grants to release after unlock.
    private func pruneExpiredLocked() -> [DirectoryGrant] {
        let now = ContinuousClock.now
        let expired = entries.filter { $0.value.expiresAt <= now }
        for path in expired.keys { entries.removeValue(forKey: path) }
        failures = failures.filter { $0.value.expiresAt > now }
        return expired.values.map(\.grant)
    }
}

struct AuthorizedSystemAccess: SystemAccess {
    static let systemGroupRoot = "/private/var/containers/Shared/SystemGroup"
    static let passesCardsPath = "/private/var/mobile/Library/Passes/Cards"

    // MARK: - Target resolution

    /// Maps a target to its real path and to the route that will be asked for it.
    /// Manual targets keep their own route; a system route is never substituted for them
    /// and a manual route is never accepted for a system target.
    static func resolve(_ target: AccessTarget, route: AccessRoute) throws -> (AccessRoute, URL) {
        switch target {
        case .appGroup(let id):
            guard route == .auto || route == .appGroup else {
                throw SystemAccessError.backendUnavailable(route)
            }
            try validateAppGroupIdentifier(id)
            guard let url = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: id)
            else { throw SystemAccessError.groupUnavailable }
            return (.appGroup, url)
        case .selectedDirectory(let url):
            guard route == .auto || route == .selectedDirectory else {
                throw SystemAccessError.backendUnavailable(route)
            }
            guard url.isFileURL, url.path.hasPrefix("/"), !url.path.contains("\0") else {
                throw SystemAccessError.invalidPath
            }
            return (.selectedDirectory, url)
        case .systemGroup(let id):
            guard route.isSystemRoute else { throw SystemAccessError.backendUnavailable(route) }
            try validateSystemGroupIdentifier(id)
            return (route, try containedURL(systemGroupRoot + "/" + id))
        case .privateDirectory(let path):
            guard route.isSystemRoute else { throw SystemAccessError.backendUnavailable(route) }
            return (route, try containedURL(path))
        case .passes:
            guard route.isSystemRoute else { throw SystemAccessError.backendUnavailable(route) }
            return (route, try containedURL(passesCardsPath))
        }
    }

    /// Builds a file URL and proves the literal path cannot walk out of the root the
    /// caller asked for. The check is purely lexical: no component may be empty, "." or
    /// "..", so nothing depends on how the file system resolves the path.
    private static func containedURL(_ path: String) throws -> URL {
        guard path.hasPrefix("/"), !path.contains("\0") else { throw SystemAccessError.invalidPath }
        let components = path.components(separatedBy: "/")
        guard components.first == "", components.count > 1 else { throw SystemAccessError.invalidPath }
        for component in components.dropFirst() {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw SystemAccessError.invalidPath
            }
        }
        return URL(fileURLWithPath: path, isDirectory: true)
    }

    static func validateSystemGroupIdentifier(_ id: String) throws {
        let prefix = "systemgroup."
        guard id.hasPrefix(prefix), id.count > prefix.count,
              !id.contains("/"), !id.contains("\\"), !id.contains("\0"),
              !id.contains(".."), !id.hasSuffix("."),
              id.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { throw SystemAccessError.invalidPath }
    }

    static func validateAppGroupIdentifier(_ id: String) throws {
        guard id.hasPrefix("group."), id.count > 6,
              !id.contains("/"), !id.contains("\\"), !id.contains("\0"), !id.contains("..")
        else { throw SystemAccessError.groupUnavailable }
    }

    // MARK: - Sandbox extension

    /// Consumes a real sandbox extension for `path`. The handle is owned by the returned
    /// value and must be released exactly once through `DirectoryGrant`.
    /// Serializes every bridge acquisition process-wide, including the
    /// synchronous tweak lease that bypasses the async gate. Held only
    /// for the bridge call itself, never across caller work.
    nonisolated(unsafe) static let bridgeSemaphore = DispatchSemaphore(value: 1)

    static func acquireExtension(
        path: String, route: AccessRoute,
        deadline: ContinuousClock.Instant? = nil
    ) throws -> SandboxExtension {
        // Bounded wait: a hung bridge call must not freeze a synchronous
        // caller (tweak lease may run on the main thread) forever.
        // Async callers pass their deadline so a queued zombie whose
        // caller already timed out never reaches the daemon.
        var waitSeconds = 20.0
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            waitSeconds = min(20, max(0, Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18))
            guard waitSeconds > 0 else { throw SystemAccessError.timedOut }
        }
        guard bridgeSemaphore.wait(timeout: .now() + waitSeconds) == .success else {
            throw SystemAccessError.timedOut
        }
        defer { bridgeSemaphore.signal() }
        if let deadline, ContinuousClock.now >= deadline {
            throw SystemAccessError.timedOut
        }
        var actual = route.bridgeIndex
        var failure: NSError?
        // Cooperative bridge deadline: loops check between attempts
        // so a zombie cannot hold the semaphore for minutes.
        let epochDeadline: Double
        if let deadline {
            let remaining = ContinuousClock.now.duration(to: deadline)
            epochDeadline = Date().timeIntervalSince1970
                + Double(remaining.components.seconds)
                + Double(remaining.components.attoseconds) / 1e18
        } else {
            epochDeadline = Date().timeIntervalSince1970 + 20
        }
        OSMSystemAccessSetDeadline(epochDeadline)
        let handle = OSMSystemAccessAcquire(path, route.bridgeIndex, &actual, &failure)
        OSMSystemAccessSetDeadline(0)
        if handle < 0 { throw mapFailure(handle: handle, actualRoute: actual, error: failure) }
        return SandboxExtension(handle: handle, route: AccessRoute(bridgeIndex: actual) ?? route)
    }

    /// Turns a failed bridge attempt into the error the UI shows. The route that actually
    /// failed, the numeric code and the readable reason are all preserved; nothing is
    /// rounded down to a generic failure and no fallback directory is substituted.
    static func mapFailure(handle: Int64, actualRoute: Int, error: NSError?) -> SystemAccessError {
        .acquisitionFailed(
            route: AccessRoute(bridgeIndex: actualRoute) ?? .auto,
            code: Int(handle),
            reason: error?.localizedDescription ?? "The system did not return a sandbox extension."
        )
    }

    private static func acquireExtensionOffPool(
        path: String, route: AccessRoute, deadline: ContinuousClock.Instant
    ) async throws -> SandboxExtension {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<SandboxExtension, any Error>) in
            acquisitionQueue.async {
                do {
                    continuation.resume(
                        returning: try AuthorizedSystemAccess.acquireExtension(
                            path: path, route: route, deadline: deadline)
                    )
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // MARK: - Acquisition

    func acquire(_ target: AccessTarget, directory: [String] = [],
                 actions: Set<AccessAction> = [.list, .read], route: AccessRoute = .auto,
                 timeout: Duration = .seconds(8), lifetime: Duration = .seconds(300)) async throws -> any AccessLease {
        try Task.checkCancellation()
        guard timeout > .zero else { throw SystemAccessError.timedOut }
        guard lifetime > .zero else { throw SystemAccessError.expired }
        let (requested, resolvedURL) = try AuthorizedSystemAccess.resolve(target, route: route)
        // SystemGroup: the bridge query needs a path inside the
        // container (group id + subpath); handing it the bare
        // container root failed -21 on the container-manager route
        // and gave hotd0g a root it refuses. Fold the directory
        // components into the acquired path itself.
        var url = resolvedURL
        var effectiveDirectory = directory
        if case .systemGroup = target {
            let subpath = directory.isEmpty ? ["Library", "Caches"] : directory
            for component in subpath {
                try DirectoryGrant.validate(component)
                url.appendPathComponent(component, isDirectory: true)
            }
            effectiveDirectory = []
        }
        let grant: DirectoryGrant
        if target.requiresSandboxExtension {
            grant = try await AuthorizedSystemAccess.acquireSystemGrant(
                url: url, directory: effectiveDirectory, route: requested, timeout: timeout
            )
        } else {
            grant = try DirectoryGrant(source: requested, url: url, directory: effectiveDirectory)
        }
        do {
            try Task.checkCancellation()
            let lease = DirectoryWorkspace(grant: grant, actions: actions, lifetime: lifetime)
            await lease.scheduleExpiry()
            return lease
        } catch {
            grant.release()
            throw error
        }
    }

    /// Only a permission failure proves a cached extension is dead.
    /// ENOENT/ENOTDIR from the descriptor walk are deterministic
    /// properties of the target path: evicting for them made every
    /// call re-acquire from the daemon, fail the same walk, and
    /// evict again — a hammer loop bypassing every cache.
    private static func isDeadGrantError(_ error: any Error) -> Bool {
        switch error {
        case SystemAccessError.permissionDenied:
            return true
        case SystemAccessError.posix(let code):
            return code == EACCES || code == EPERM
        default:
            return false
        }
    }

    /// Descriptor exhaustion is local and transient: the cached
    /// grant is not dead (never evict/negative-cache it), and a
    /// fresh daemon acquisition needs descriptors too, so falling
    /// through from a failed ancestor walk only burns a daemon
    /// ask to fail the same way. Throw and let the caller stop.
    static func isDescriptorExhaustion(_ error: any Error) -> Bool {
        if case SystemAccessError.posix(let code) = error {
            return code == EMFILE || code == ENFILE
        }
        return false
    }

    /// Acquires a system grant, reusing a cached ancestor extension
    /// when one is live and otherwise consuming a new extension under
    /// the global gate. The timeout covers only the daemon attempt,
    /// never time spent queued behind another caller.
    static func acquireSystemGrant(
        url: URL, directory: [String], route: AccessRoute, timeout: Duration,
        cache: AncestorGrantCache = .shared, gate: AcquireGate = .shared,
        bypassNegativeCache: Bool = false
    ) async throws -> DirectoryGrant {
        // Cached ancestor coverage first: no daemon call at all. If the
        // descriptor walk fails (extension covers only its own
        // directory, WQFiles container note), fall through to a real
        // acquisition of the exact path instead of failing.
        // Wallet Cards keeps its leaf grant: a cached Library ancestor
        // covering the path does not prove Passes subtree writability.
        // Canonicalize once: /var vs /private/var spellings must
        // share one cache key or each misses the other's grant and
        // negative entry and re-acquires from the daemon (stage 13).
        let canonicalPath = url.path.hasPrefix("/var/")
            ? "/private" + url.path : url.path
        let isWalletCards = canonicalPath == passesCardsPath
            || canonicalPath.hasPrefix(passesCardsPath + "/")
        let hitGeneration = cache.currentGeneration
        if let hit = cache.retainedGrantCovering(path: canonicalPath, route: route) {
            // Wallet: only an exact Cards leaf hit counts; a Library
            // ancestor hit does not prove Passes writability.
            if isWalletCards, !hit.relative.isEmpty {
                hit.grant.release()
            } else {
                do {
                    return try DirectoryGrant(
                        parent: hit.grant, directory: hit.relative + directory)
                } catch is CancellationError {
                    hit.grant.release()
                    throw CancellationError()
                } catch {
                    hit.grant.release()
                    // Exact-root hit: re-acquiring the same root
                    // cannot fix a deterministic directory walk
                    // failure, and repeating it per call hammers
                    // the daemon bypassing every cache.
                    if hit.relative.isEmpty {
                        // Possibly a dead cached extension: evict so
                        // the next call re-acquires once instead of
                        // failing until TTL expiry. Permission errors
                        // only — a deterministic ENOENT/ENOTDIR walk
                        // failure keeps the grant, so repeat calls
                        // fail at the walk without touching the daemon.
                        if isDeadGrantError(error) {
                            cache.evict(path: canonicalPath, generation: hitGeneration)
                            // Negative-cache the refusal too: evict
                            // alone makes the next call re-acquire
                            // from the daemon, fail the same walk,
                            // and evict again — a hammer loop.
                            if let accessError = error as? SystemAccessError {
                                cache.storeFailure(accessError, for: canonicalPath, route: route, generation: hitGeneration)
                            }
                        }
                        throw error
                    }
                    if isDeadGrantError(error) {
                        cache.evict(path: hit.key, generation: hitGeneration)
                    }
                    // EMFILE/ENFILE: a fresh daemon acquire
                    // needs descriptors too; do not fall through.
                    if isDescriptorExhaustion(error) {
                        throw error
                    }
                }
            }
        }
        if !bypassNegativeCache,
           let negative = cache.negativeError(for: canonicalPath, route: route) {
            throw negative
        }
        let generation = cache.currentGeneration
        return try await gate.withSlot {
            // Recheck inside the slot: waiters queued behind a failed
            // attempt passed the pre-gate check before the negative
            // entry existed and would each re-hammer a refusing daemon.
            if !bypassNegativeCache,
               let negative = cache.negativeError(for: canonicalPath, route: route) {
                throw negative
            }
            if let hit = cache.retainedGrantCovering(path: canonicalPath, route: route) {
                if isWalletCards, !hit.relative.isEmpty {
                    hit.grant.release()
                } else {
                    do {
                        return try DirectoryGrant(
                            parent: hit.grant, directory: hit.relative + directory)
                    } catch is CancellationError {
                        hit.grant.release()
                        throw CancellationError()
                    } catch {
                        hit.grant.release()
                        if hit.relative.isEmpty {
                            if isDeadGrantError(error) {
                                cache.evict(path: canonicalPath, generation: generation)
                                if let accessError = error as? SystemAccessError {
                                    cache.storeFailure(accessError, for: canonicalPath, route: route, generation: generation)
                                }
                            }
                            throw error
                        }
                        // Covering ancestor walk failed: cached
                        // extension may be dead. Evict on permission
                        // errors so siblings don't repeat hit-fail ->
                        // daemon forever; keep it on deterministic
                        // ENOENT/ENOTDIR. Fall through to a fresh
                        // acquire below — except EMFILE/ENFILE,
                        // where a fresh acquire needs descriptors
                        // too and only burns a daemon ask.
                        if isDeadGrantError(error) {
                            cache.evict(path: hit.key, generation: generation)
                        }
                        if isDescriptorExhaustion(error) {
                            throw error
                        }
                    }
                }
            }
            do {
                let root = try await openWithin(timeout) {
                    let consumed = try await acquireExtensionOffPool(
                        path: canonicalPath, route: route,
                        deadline: ContinuousClock.now.advanced(by: timeout))
                    return try DirectoryGrant(
                        source: consumed.route, url: url, directory: [],
                        extensionHandle: consumed.handle
                    )
                }
                // Store before the child walk: if the walk fails
                // deterministically, the cached root makes the next
                // call fail at the walk (relative empty -> throw)
                // instead of re-acquiring from the daemon every time.
                cache.store(root, for: canonicalPath, route: root.source,
                            generation: generation)
                do {
                    let child = try DirectoryGrant(parent: root, directory: directory)
                    // Creator retain transferred to child (init(parent:)
                    // takes ownership); cache holds its own retain.
                    // Releasing here killed the cached grant when the
                    // first lease closed.
                    return child
                } catch {
                    root.release()
                    // Fresh grant, permission walk failure: the
                    // cached root would make the next call repeat
                    // hit -> evict -> daemon. Negative-cache it.
                    if isDeadGrantError(error),
                       let accessError = error as? SystemAccessError {
                        cache.evict(path: canonicalPath)
                        cache.storeFailure(accessError, for: canonicalPath, route: route,
                                           generation: generation)
                    }
                    throw error
                }
            } catch let error as SystemAccessError {
                // permissionDenied from opening the fresh grant is
                // the same deterministic refusal class; without the
                // negative entry every call re-asks the daemon.
                if case .acquisitionFailed = error {
                    cache.storeFailure(error, for: canonicalPath, route: route, generation: generation)
                } else if case .permissionDenied = error {
                    cache.storeFailure(error, for: canonicalPath, route: route, generation: generation)
                }
                throw error
            }
        }
    }

    static func openWithin(_ timeout: Duration, operation: @escaping @Sendable () async throws -> DirectoryGrant)
        async throws -> DirectoryGrant {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        // A blocked provider may outlive the caller, so ownership travels through a relay
        // instead of the stream: whoever loses the race releases the grant exactly once.
        let relay = GrantRelay()
        let (stream, channel) = AsyncStream<OpenOutcome>.makeStream()
        let worker = Task.detached {
            do {
                let grant = try await operation()
                if !relay.offer(.success(grant)) { grant.release() }
            } catch {
                _ = relay.offer(.failure(error))
            }
            _ = channel.yield(.settled)
        }
        let timer = Task {
            try await Task.sleep(until: deadline, clock: .continuous)
            // Wake the caller only when the timeout is what settled the attempt; a result
            // that already won the relay is the caller's to take.
            if relay.offer(.failure(SystemAccessError.timedOut)) { _ = channel.yield(.settled) }
        }
        defer {
            relay.close()
            channel.finish()
            worker.cancel()
            timer.cancel()
        }
        var iterator = stream.makeAsyncIterator()
        guard await iterator.next() != nil else { throw CancellationError() }
        guard let delivered = relay.take() else { throw CancellationError() }
        switch delivered {
        case .success(let grant):
            do {
                try Task.checkCancellation()
                guard ContinuousClock.now < deadline else { throw SystemAccessError.timedOut }
                return grant
            } catch {
                grant.release()
                throw error
            }
        case .failure(let error):
            try Task.checkCancellation()
            guard ContinuousClock.now < deadline else { throw SystemAccessError.timedOut }
            throw error
        }
    }

    func release(_ lease: any AccessLease) async {
        await lease.close()
    }
}

/// Marker streamed from the worker to the caller. The result itself never travels through
/// the stream, so an unread value cannot leak a descriptor.
private enum OpenOutcome: Sendable {
    case settled
}

/// Hands one result from the worker to the caller exactly once.
///
/// First writer wins: a second producer — the timeout timer arriving after a grant, or a
/// grant arriving after the timeout — is rejected, so a stored result is never overwritten
/// and a grant can never be orphaned.
private final class GrantRelay: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Result<DirectoryGrant, any Error>?
    private var settled = false

    /// Producer side. Returns false when a result is already waiting or the caller settled;
    /// the producer then owns the grant and must release it.
    func offer(_ result: Result<DirectoryGrant, any Error>) -> Bool {
        lock.lock()
        if settled || stored != nil {
            lock.unlock()
            return false
        }
        stored = result
        lock.unlock()
        return true
    }

    /// Caller side. Takes ownership, or nil when nobody delivered.
    func take() -> Result<DirectoryGrant, any Error>? {
        lock.lock()
        let result = stored
        stored = nil
        settled = true
        lock.unlock()
        return result
    }

    /// Caller side. Closes the relay; a grant that arrives later is released by the producer.
    func close() {
        lock.lock()
        let result = stored
        stored = nil
        settled = true
        lock.unlock()
        switch result {
        case .success(let grant): grant.release()
        case .failure, .none: break
        }
    }
}

/// An opened directory plus the resources that made it reachable.
///
/// `release()` is one-shot: the descriptor is closed first, then the security-scoped
/// resource is stopped, then the consumed sandbox extension is released. Every path that
/// abandons the grant — a failed open, a cancelled caller, a late result after a timeout,
/// `close()`, or plain deallocation — ends in the same single release.
final class DirectoryGrant: @unchecked Sendable {
    let fd: Int32
    let root: URL
    let source: AccessRoute
    private let scopedURL: URL?
    private let extensionHandle: Int64
    /// Cached ancestor grant this grant was reopened from, retained
    /// until this grant fully releases so the covering extension
    /// outlives it.
    private let parent: DirectoryGrant?
    // Guards `retainCount`. `fd`, `root`, `source` and `scopedURL` are
    // immutable after init. The count starts at one (the creator);
    // the ancestor cache and child grants each hold one more.
    private let stateLock = NSLock()
    private var retainCount = 1

    init(source: AccessRoute, url: URL, directory: [String], extensionHandle: Int64 = -1) throws {
        let scoped = source == .selectedDirectory && url.startAccessingSecurityScopedResource()
        var current = osmOpenDirectory(url.path)
        var location = url
        do {
            guard current >= 0 else { throw SystemAccessError.system() }
            for component in directory {
                try Task.checkCancellation()
                try Self.validate(component)
                let child = osmOpenChild(current, component)
                guard child >= 0 else { throw SystemAccessError.system() }
                Darwin.close(current)
                current = child
                location.appendPathComponent(component, isDirectory: true)
            }
        } catch {
            if current >= 0 { Darwin.close(current) }
            if scoped { url.stopAccessingSecurityScopedResource() }
            if extensionHandle >= 0 { OSMSystemAccessRelease(extensionHandle) }
            throw error
        }
        self.fd = current
        self.root = location
        self.source = source
        self.scopedURL = scoped ? url : nil
        self.extensionHandle = extensionHandle
        self.parent = nil
    }

    /// Child grant under a cached ancestor: reopens the ancestor
    /// descriptor and walks `directory` descriptor-by-descriptor,
    /// consuming no new sandbox extension. Takes ownership of one
    /// retain on `parent`.
    init(parent: DirectoryGrant, directory: [String]) throws {
        // openat(parent, ".") — the same osmOpenChild flags as every
        // component walk (O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC),
        // and the same reopen osmListDirectory already uses under a
        // grant — instead of F_DUPFD_CLOEXEC: a dup shares the
        // parent's open file description, so this grant and the
        // cached ancestor would share one file offset (and status
        // flags), and any offset-moving use of either descriptor
        // would disturb the other. Reopening "." gives this grant
        // an independent description of the same directory.
        var current = osmOpenChild(parent.fd, ".")
        var location = parent.root
        do {
            guard current >= 0 else { throw SystemAccessError.system() }
            for component in directory {
                try Task.checkCancellation()
                try Self.validate(component)
                let child = osmOpenChild(current, component)
                guard child >= 0 else { throw SystemAccessError.system() }
                Darwin.close(current)
                current = child
                location.appendPathComponent(component, isDirectory: true)
            }
        } catch {
            if current >= 0 { Darwin.close(current) }
            // Ownership of the parent retain stays with the caller on
            // failure; releasing here too double-decremented the
            // refcount and closed the cached ancestor early.
            throw error
        }
        self.fd = current
        self.root = location
        self.source = parent.source
        self.scopedURL = nil
        self.extensionHandle = -1
        self.parent = parent
    }

    /// Adds one retain. Returns false once fully released.
    @discardableResult
    func retain() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard retainCount > 0 else { return false }
        retainCount += 1
        return true
    }

    /// Closes the descriptor, stops the scoped resource, then releases the extension.
    /// Safe from any thread and from `deinit`; runs at most once.
    func release() {
        stateLock.lock()
        guard retainCount > 0 else { stateLock.unlock(); return }
        retainCount -= 1
        let finished = retainCount == 0
        stateLock.unlock()
        guard finished else { return }
        Darwin.close(fd)
        scopedURL?.stopAccessingSecurityScopedResource()
        if extensionHandle >= 0 { OSMSystemAccessRelease(extensionHandle) }
        parent?.release()
    }

    var isReleased: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return retainCount == 0
    }

    deinit { release() }

    static func validate(_ name: String) throws {
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"),
              !name.contains("\\"), !name.contains("\0"), !name.hasPrefix(".osmium-stage-")
        else { throw SystemAccessError.invalidPath }
    }
}

/// Snapshot of the bridge's own view of every route. Reads static state only, so it is
/// safe to call from diagnostics and tests without touching a device path.
enum SystemAccessDiagnostics {
    /// Domain of every error the bridge produces.
    static var errorDomain: String { OSMSystemAccessErrorDomain }

    static func current() -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in OSMSystemAccessDiagnostics() {
            result[key] = String(describing: value)
        }
        return result
    }

    /// Route availability as the bridge sees it: OS version and entitlements only, no
    /// path is opened and no connection is made.
    static func bridgeStatus() -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in OSMSystemAccessBridgeStatus() {
            result[key] = String(describing: value)
        }
        return result
    }

    /// One raw bridge attempt, including the failure it produced. The bridge rejects a
    /// malformed request before it reaches any system service, so this is the seam that
    /// lets tests verify the error mapping without a device capability.
    static func attempt(path: String, route: AccessRoute) -> (handle: Int64, actualRoute: Int, error: NSError?) {
        guard AuthorizedSystemAccess.bridgeSemaphore.wait(timeout: .now() + 20) == .success else {
            return (-2, route.bridgeIndex, NSError(
                domain: OSMSystemAccessErrorDomain, code: -2,
                userInfo: [NSLocalizedDescriptionKey: "Bridge busy: another acquisition is in flight."]))
        }
        defer { AuthorizedSystemAccess.bridgeSemaphore.signal() }
        var actual = route.bridgeIndex
        var failure: NSError?
        OSMSystemAccessSetDeadline(Date().timeIntervalSince1970 + 12)
        let handle = OSMSystemAccessAcquire(path, route.bridgeIndex, &actual, &failure)
        OSMSystemAccessSetDeadline(0)
        // Callers only need the code/error; do not leak the extension.
        if handle >= 0 { OSMSystemAccessRelease(handle) }
        return (handle, actual, failure)
    }
}
