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
        lock.lock()
        if prepared, let preparedAt,
           Date().timeIntervalSince(preparedAt) < Self.reprepareAfter {
            lock.unlock()
            return
        }
        if let inFlight = prepareTask {
            lock.unlock()
            try await inFlight.value
            return
        }
        let task = Task { try await self.performPrepare() }
        prepareTask = task
        lock.unlock()
        defer {
            // Only clear our own task: a cancelled waiter must not
            // clear the slot while performPrepare still runs, or the
            // next prepare() would double-run acquisitions.
            lock.lock()
            if prepareTask == task { prepareTask = nil }
            lock.unlock()
        }
        try await task.value
    }

    private func performPrepare() async throws {
        lock.lock()
        let staleLeases = leases
        leases = []
        libraryGranted = false
        // Accessors must not hand out roots backed by the leases
        // being closed below while re-prepare runs.
        prepared = false
        preparedAt = nil
        lock.unlock()
        for lease in staleLeases { await lease.close() }
        let route = routes.route
        var failures: [String] = []

        // Library: call tones + passcode keypad caches.
        do {
            let lease = try await acquire("/private/var/mobile/Library", route: route)
            lock.lock(); leases.append(lease); libraryGranted = true; lock.unlock()
        } catch {
            failures.append("Library: \(error.localizedDescription)")
        }
        // Data/Application: per-app sounds / launch artwork / phone.
        do {
            let lease = try await acquire(
                "/private/var/mobile/Containers/Data/Application", route: route)
            let scanned = Self.scanContainers(
                root: "/private/var/mobile/Containers/Data/Application")
            lock.lock(); leases.append(lease); appContainers = scanned; lock.unlock()
        } catch {
            // Clear stale mapping: listing containers whose lease
            // just failed would fake availability until write time.
            lock.lock(); appContainers = [:]; lock.unlock()
            failures.append("App Data: \(error.localizedDescription)")
        }
        // AppGroup: shared group containers.
        do {
            let lease = try await acquire(
                "/private/var/mobile/Containers/Shared/AppGroup", route: route)
            let scanned = Self.scanContainers(
                root: "/private/var/mobile/Containers/Shared/AppGroup")
            lock.lock(); leases.append(lease); groupContainers = scanned; lock.unlock()
        } catch {
            lock.lock(); groupContainers = [:]; lock.unlock()
            failures.append("App Groups: \(error.localizedDescription)")
        }

        lock.lock()
        let usable = libraryGranted || !appContainers.isEmpty
        if usable {
            prepared = true
            preparedAt = Date()
        }
        lock.unlock()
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
        guard let url = appContainers[app.id] else {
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
        guard let url = groupContainers[group] else {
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
        guard let url = appContainers[DialerKeypadEngine.phoneBundleIdentifier] else {
            throw MediaAccessError.unknownApplication(
                DialerKeypadEngine.phoneBundleIdentifier)
        }
        return MediaAuthorizedRoot(
            url: url, scopeIdentifier: DialerKeypadEngine.phoneBundleIdentifier)
    }
}
