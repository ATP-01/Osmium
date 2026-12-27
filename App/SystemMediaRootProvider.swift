import Foundation

/// Real media root provider backed by the SystemAccess engine.
///
/// Previously production wiring passed `nil`, so the media page always
/// reported "provider not connected" (device 2026-12-26). `prepare()`
/// acquires the three ancestor roots the media engines need — Library,
/// Data/Application, AppGroup — through the serialized, cached engine
/// and holds the leases; container identity comes from each
/// container's mobile-container-manager metadata plist, the same
/// source the app-directory engine uses. Accessors throw honestly
/// when a root was refused instead of substituting a sandbox path.
final class SystemMediaRootProvider: MediaRootProviding, @unchecked Sendable {
    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    // Guards the mutable state below; accessors are synchronous
    // (engine closures are) while prepare() is async.
    private let lock = NSLock()
    private var leases: [any AccessLease] = []
    private var appContainers: [String: URL] = [:]
    private var groupContainers: [String: URL] = [:]
    private var libraryGranted = false
    private var prepared = false
    private var preparedAt: Date?
    private var partial = false
    private var lastFailures: [String] = []
    private var prepareTask: Task<Void, any Error>?
    /// Leases live 15 minutes; re-prepare before they expire instead
    /// of reporting prepared with dead leases (fake success).
    static let reprepareAfter: TimeInterval = 10 * 60

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared
    ) {
        self.access = access
        self.routes = routes
    }

    func prepare() async throws {
        // Partial prepare retries soon (failed roots only get another
        // chance) instead of locking the failure in for ten minutes.
        // NSLock.lock() is unavailable in async contexts (Swift 6);
        // scoped withLock is the async-safe form.
        enum Start { case fresh, join(Task<Void, any Error>), run(Task<Void, any Error>) }
        let start: Start = lock.withLock {
            let freshWindow = partial ? 30 : Self.reprepareAfter
            if prepared, let preparedAt,
               Date().timeIntervalSince(preparedAt) < freshWindow {
                return .fresh
            }
            if let inFlight = prepareTask { return .join(inFlight) }
            let task = Task { try await self.performPrepare() }
            prepareTask = task
            return .run(task)
        }
        switch start {
        case .fresh:
            return
        case .join(let inFlight):
            try await inFlight.value
        case .run(let task):
            defer {
                // Only clear our own task: a cancelled waiter must not
                // clear the slot while performPrepare still runs, or the
                // next prepare() would double-run acquisitions.
                lock.withLock { if prepareTask == task { prepareTask = nil } }
            }
            try await task.value
        }
    }

    private func performPrepare() async throws {
        let staleLeases: [any AccessLease] = lock.withLock {
            let stale = leases
            leases = []
            libraryGranted = false
            // Accessors must not hand out roots backed by the leases
            // being closed below while re-prepare runs.
            prepared = false
            preparedAt = nil
            return stale
        }
        for lease in staleLeases { await lease.close() }
        // Lease lifetime runs from acquisition, not prepare end:
        // stamp freshness from the start so roots are never handed
        // out after the earliest lease expires.
        let prepareStartedAt = Date()
        let route = routes.route
        var failures: [String] = []

        // Library: call tones + passcode keypad caches.
        do {
            let lease = try await acquire("/private/var/mobile/Library", route: route)
            lock.withLock { leases.append(lease); libraryGranted = true }
        } catch {
            failures.append("Library: \(error.localizedDescription)")
        }
        // Data/Application: per-app sounds / launch artwork / phone.
        do {
            let lease = try await acquire(
                "/private/var/mobile/Containers/Data/Application", route: route)
            let scanned = Self.scanContainers(
                root: "/private/var/mobile/Containers/Data/Application")
            lock.withLock { leases.append(lease); appContainers = scanned }
        } catch {
            // Clear stale mapping: listing containers whose lease
            // just failed would fake availability until write time.
            lock.withLock { appContainers = [:] }
            failures.append("App Data: \(error.localizedDescription)")
        }
        // AppGroup: shared group containers.
        do {
            let lease = try await acquire(
                "/private/var/mobile/Containers/Shared/AppGroup", route: route)
            let scanned = Self.scanContainers(
                root: "/private/var/mobile/Containers/Shared/AppGroup")
            lock.withLock { leases.append(lease); groupContainers = scanned }
        } catch {
            lock.withLock { groupContainers = [:] }
            failures.append("App Groups: \(error.localizedDescription)")
        }

        let usable: Bool = lock.withLock {
            let usable = libraryGranted || !appContainers.isEmpty || !groupContainers.isEmpty
            if usable {
                prepared = true
                preparedAt = prepareStartedAt
                partial = !failures.isEmpty
                lastFailures = failures
            }
            return usable
        }
        guard usable else {
            throw MediaAccessError.providerRejected(
                failures.joined(separator: "; "))
        }
    }

    private func acquire(_ path: String, route: AccessRoute) async throws -> any AccessLease {
        try await access.acquire(
            .privateDirectory(path),
            directory: [],
            actions: Set(AccessAction.allCases),
            route: route,
            timeout: .seconds(12),
            lifetime: .seconds(15 * 60)
        )
    }

    /// Maps bundle/group identifier -> container URL from metadata
    /// plists. Unreadable containers are skipped, never guessed.
    static func scanContainers(root: String) -> [String: URL] {
        // Metadata plist + containermanager xattr fallback.
        ContainerIdentity.scan(root: root)
    }

    func installedApps() -> [MediaTargetApp] {
        lock.lock(); defer { lock.unlock() }
        guard let preparedAt,
              Date().timeIntervalSince(preparedAt) < 15 * 60 else { return [] }
        return appContainers.keys.sorted().map { MediaTargetApp(id: $0, name: $0) }
    }

    /// Leases expire after 15 minutes; accessors must not hand out
    /// roots backed by dead leases (fake success).
    private func checkFreshLocked() throws {
        guard let preparedAt,
              Date().timeIntervalSince(preparedAt) < 15 * 60 else {
            throw MediaAccessError.authorizationUnavailable
        }
    }

    func appContainerRoot(for app: MediaTargetApp) throws -> MediaAuthorizedRoot {
        lock.lock(); defer { lock.unlock() }
        try checkFreshLocked()
        guard let url = ContainerIdentity.container(
            in: appContainers, forIdentifier: app.id) else {
            // Surface the recorded refusal instead of a bare
            // unknown-app when the App Data root was denied.
            if let failure = lastFailures.first(where: { $0.hasPrefix("App Data:") }) {
                throw MediaAccessError.providerRejected(failure)
            }
            throw MediaAccessError.unknownApplication(app.id)
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: app.id, label: app.name)
    }

    func appGroupIdentifiers(for app: MediaTargetApp) -> [String] {
        // Group ownership per app is not recorded in container
        // metadata; report none rather than guessing. Group roots
        // remain reachable when an engine names a group directly.
        []
    }

    func appGroupRoot(for app: MediaTargetApp, group: String) throws -> MediaAuthorizedRoot {
        lock.lock(); defer { lock.unlock() }
        try checkFreshLocked()
        guard let url = ContainerIdentity.container(
            in: groupContainers, forIdentifier: group) else {
            throw MediaAccessError.unknownApplication(group)
        }
        return MediaAuthorizedRoot(url: url, scopeIdentifier: group, label: group)
    }

    func callToneRoot() throws -> MediaAuthorizedRoot {
        lock.lock(); defer { lock.unlock() }
        try checkFreshLocked()
        guard libraryGranted else { throw MediaAccessError.authorizationUnavailable }
        return MediaAuthorizedRoot(
            url: URL(
                fileURLWithPath: "/private/var/mobile/Library/CallServices/Greetings/default",
                isDirectory: true),
            scopeIdentifier: "call-tones")
    }

    func passcodeLibraryRoot() throws -> MediaAuthorizedRoot {
        lock.lock(); defer { lock.unlock() }
        try checkFreshLocked()
        guard libraryGranted else { throw MediaAccessError.authorizationUnavailable }
        return MediaAuthorizedRoot(
            url: URL(fileURLWithPath: "/private/var/mobile/Library", isDirectory: true),
            scopeIdentifier: "system-library")
    }

    func phoneContainerRoot() throws -> MediaAuthorizedRoot {
        lock.lock(); defer { lock.unlock() }
        try checkFreshLocked()
        guard let url = ContainerIdentity.container(
            in: appContainers,
            forIdentifier: DialerKeypadEngine.phoneBundleIdentifier) else {
            throw MediaAccessError.unknownApplication(
                DialerKeypadEngine.phoneBundleIdentifier)
        }
        return MediaAuthorizedRoot(
            url: url, scopeIdentifier: DialerKeypadEngine.phoneBundleIdentifier)
    }
}
