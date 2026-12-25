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
    static func acquireExtension(path: String, route: AccessRoute) throws -> SandboxExtension {
        var actual = route.bridgeIndex
        var failure: NSError?
        let handle = OSMSystemAccessAcquire(path, route.bridgeIndex, &actual, &failure)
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

    private static func acquireExtensionOffPool(path: String, route: AccessRoute) async throws
        -> SandboxExtension {
        try await withCheckedThrowingContinuation {
            (continuation: CheckedContinuation<SandboxExtension, any Error>) in
            acquisitionQueue.async {
                do {
                    continuation.resume(
                        returning: try AuthorizedSystemAccess.acquireExtension(path: path, route: route)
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
        let grant = try await AuthorizedSystemAccess.openWithin(timeout) {
            let (requested, url) = try AuthorizedSystemAccess.resolve(target, route: route)
            guard target.requiresSandboxExtension else {
                return try DirectoryGrant(source: requested, url: url, directory: directory)
            }
            // The extension is consumed first, so every descriptor opened below is
            // covered by it. A failed open releases it inside DirectoryGrant.init.
            let consumed = try await AuthorizedSystemAccess.acquireExtensionOffPool(
                path: url.path, route: requested
            )
            return try DirectoryGrant(source: consumed.route, url: url, directory: directory,
                                      extensionHandle: consumed.handle)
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
    // Guards `released`. `fd`, `root`, `source` and `scopedURL` are immutable after init.
    private let stateLock = NSLock()
    private var released = false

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
    }

    /// Closes the descriptor, stops the scoped resource, then releases the extension.
    /// Safe from any thread and from `deinit`; runs at most once.
    func release() {
        stateLock.lock()
        guard !released else { stateLock.unlock(); return }
        released = true
        stateLock.unlock()
        Darwin.close(fd)
        scopedURL?.stopAccessingSecurityScopedResource()
        if extensionHandle >= 0 { OSMSystemAccessRelease(extensionHandle) }
    }

    var isReleased: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return released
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
        var actual = route.bridgeIndex
        var failure: NSError?
        let handle = OSMSystemAccessAcquire(path, route.bridgeIndex, &actual, &failure)
        return (handle, actual, failure)
    }
}
