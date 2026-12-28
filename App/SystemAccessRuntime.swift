import Darwin
import Dispatch
import Foundation
import UIKit

/// Container identity from metadata plist, falling back to the
/// containermanager xattr (upstream: metadata is often unreadable).
/// Used inside an already-granted ancestor lease; never acquires.
enum ContainerIdentity {
    static func identifier(atContainerPath path: String) -> String? {
        let metadata = (path as NSString).appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist")
        // Bounded read (stage 33, see InstanceResolver).
        if let plist = AppPathSafety.readPlistDictionary(atPath: metadata),
           let identifier = plist["MCMMetadataIdentifier"] as? String,
           AppPathSafety.isValidBundleID(identifier) {
            return identifier
        }
        for key in AppPathSafety.containerIdentityXattrNames {
            // Shared parser (audit G3/A7): plist blob,
            // identifier: line, or plain — validated, never
            // "bplist00..." text garbage.
            if let data = AppPathSafety.readExtendedAttributeData(
                    path: path, name: key),
               let identifier = AppPathSafety.containerIdentity(
                    from: data) {
                return identifier
            }
        }
        return nil
    }

    /// identifier -> container URL for every readable child of `root`.
    static func scan(root: String) -> [String: URL] {
        scanDetailed(root: root).containers
    }

    /// Scan that distinguishes "root could not be listed" (grant
    /// ineffective / permission) from "listed fine, identifier
    /// absent" — callers must not present a listing failure as a
    /// benign never-used empty state. `identitiesUnreadable` is
    /// true when children exist but not one identity could be
    /// read, which is likewise a permission shape, not absence.
    static func scanDetailed(root: String)
        -> (containers: [String: URL], listingFailed: Bool,
            identitiesUnreadable: Bool, unreadableCount: Int)
    {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: root)
        else { return ([:], true, false, 0) }
        var result: [String: URL] = [:]
        var unreadableCount = 0
        // Sorted + case-folded dedupe (stage 52): bundle/group
        // identifiers are case-insensitive in practice, so two
        // containers claiming case-variant spellings of one
        // identifier are one identity — the exact dictionary
        // kept both (duplicate installed-app rows, and which
        // container a folded lookup meant depended on listing
        // order overwriting).
        // Stage 53: first-in-sorted-order winning is still an
        // arbitrary pick between two containers claiming one
        // identity (a stale/forged PosterBoard/Phone/group
        // container sorted first received the write, and the
        // readback inside that same wrong container verified
        // it). An ambiguous identity resolves to neither:
        // excluded from the map and counted unreadable, so
        // appearance/media lookups fail honestly instead of
        // writing into a guessed container.
        var ambiguous = Set<String>()
        for name in names.sorted() {
            let container = (root as NSString).appendingPathComponent(name)
            if let identifier = identifier(atContainerPath: container) {
                let folded = identifier.lowercased()
                if ambiguous.contains(folded) {
                    unreadableCount += 1
                } else if let existing = result.keys.first(where: {
                    $0.lowercased() == folded
                }) {
                    result.removeValue(forKey: existing)
                    ambiguous.insert(folded)
                    unreadableCount += 1
                } else {
                    result[identifier] = URL(
                        fileURLWithPath: container,
                        isDirectory: true)
                }
            } else {
                // Only directories can be containers; a stray file
                // must not turn a benign absence into an auth error.
                var isDirectory: ObjCBool = false
                // Only UUID-named directories can be containers; a
                // stray junk directory must not permanently break
                // the never-used empty state (stage 9).
                if UUID(uuidString: name) != nil,
                   FileManager.default.fileExists(atPath: container, isDirectory: &isDirectory),
                   isDirectory.boolValue {
                    unreadableCount += 1
                }
            }
        }
        return (result, false, unreadableCount > 0 && result.isEmpty, unreadableCount)
    }

    /// Case-folded identifier lookup (stage 52): the metadata
    /// spelling can differ in case from the identifier an
    /// engine names (PosterBoard, Phone, an app group), and
    /// the exact dictionary lookup read that container as
    /// absent/unavailable. Exact key first, then the folded
    /// match in sorted-key order for determinism.
    static func container(
        in containers: [String: URL],
        forIdentifier identifier: String
    ) -> URL? {
        if let exact = containers[identifier] { return exact }
        return containers.keys.sorted().first {
            $0.lowercased() == identifier.lowercased()
        }.flatMap { containers[$0] }
    }
}

private nonisolated(unsafe) let appearanceContainerResolutionQueue = DispatchQueue(
    label: "atp01.osmium.appearance-container-resolution", qos: .userInitiated
)

struct SystemAppearanceAuthorizationProvider: AppearanceAuthorizationProvider {
    let routes: SystemAccessRouteStore

    init(routes: SystemAccessRouteStore = .shared) {
        self.routes = routes
    }

    func appearanceAuthorizer() -> (any AppearanceLocationAuthorizer)? {
        SystemAppearanceLocationAuthorizer(routes: routes)
    }
}

struct SystemAppearanceLocationAuthorizer: AppearanceLocationAuthorizer {
    typealias ContainerResolver = @Sendable (String, AccessRoute) async throws -> URL

    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    private let containerResolver: ContainerResolver?

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        containerResolver: ContainerResolver? = nil
    ) {
        self.access = access
        self.routes = routes
        self.containerResolver = containerResolver
    }

    func withAuthorizedRoot<T: Sendable>(
        for location: AppearanceSystemLocation,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let route = routes.route
        // CarPlay/PosterBoard production path: grant the
        // Data/Application ancestor FIRST, then identify the
        // container inside the lease (upstream order). The old
        // order ran an inode full-scan with per-candidate acquires
        // before any grant — the discard/-6 shape seen on device.
        if containerResolver == nil {
            switch location {
            case .carPlayWallpaperCache, .posterBoardContainer:
                let identifier = location == .posterBoardContainer
                    ? "com.apple.PosterBoard" : "com.apple.CarPlayWallpaper"
                let lease = try await access.acquire(
                    .privateDirectory("/private/var/mobile/Containers/Data/Application"),
                    directory: [],
                    actions: Set(AccessAction.allCases),
                    route: route,
                    timeout: .seconds(12),
                    lifetime: .seconds(15 * 60)
                )
                do {
                    let scan = ContainerIdentity.scanDetailed(
                        root: "/private/var/mobile/Containers/Data/Application")
                    // A listing/identity failure is a permission
                    // shape, never a benign never-used empty state.
                    if scan.listingFailed || scan.identitiesUnreadable {
                        throw AppearanceError.authorizationFailed(String(
                            format: NSLocalizedString(
                                "appearance.error.container_unreadable_format", comment: ""),
                            identifier))
                    }
                    guard let container = ContainerIdentity.container(
                        in: scan.containers,
                        forIdentifier: identifier)
                    else {
                        // Partial unreadability: the target container
                        // may exist with an unreadable identity.
                        // Absence is only proven when every child
                        // identity was read.
                        if scan.unreadableCount > 0 {
                            throw AppearanceError.authorizationFailed(String(
                                format: NSLocalizedString(
                                    "appearance.error.container_unreadable_format", comment: ""),
                                identifier))
                        }
                        // No CarPlayWallpaper container at all means
                        // CarPlay wallpapers were never used: an
                        // empty state for listing, an honest error
                        // for writes. PosterBoard keeps the generic
                        // authorization failure.
                        if location == .carPlayWallpaperCache {
                            throw AppearanceError.carPlayCacheNotFound
                        }
                        throw AppearanceError.authorizationFailed(String(
                            format: NSLocalizedString(
                                "appearance.error.no_verified_container_format", comment: ""),
                            identifier))
                    }
                    let root = location == .posterBoardContainer
                        ? container
                        : container.appendingPathComponent(
                            "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images",
                            isDirectory: true)
                    let result = try await operation(root)
                    await access.release(lease)
                    return result
                } catch {
                    await access.release(lease)
                    throw error
                }
            case .springBoard, .webClips, .custom:
                break
            }
        }
        let root = try await rootURL(for: location, route: route)
        // Grant ancestor roots, not leaves (upstream pattern): the deep
        // CarPlay wallpaper cache directory resolves to a discarded token
        // on device while the Data/Application parent grants reliably, and
        // iOS refuses SpringBoard/WebClips leaf grants while the Library
        // grant covers them. The consumed extension covers the subtree
        // the operation walks.
        let acquireRoot: URL
        switch location {
        case .carPlayWallpaperCache, .posterBoardContainer:
            // Both containers live under Data/Application; grant that
            // ancestor like CarPlay instead of the container leaf.
            acquireRoot = URL(
                fileURLWithPath: "/private/var/mobile/Containers/Data/Application",
                isDirectory: true)
        case .springBoard, .webClips:
            acquireRoot = URL(
                fileURLWithPath: "/private/var/mobile/Library", isDirectory: true)
        case .custom:
            acquireRoot = root
        }
        let lease = try await access.acquire(
            .privateDirectory(acquireRoot.path),
            directory: [],
            actions: Set(AccessAction.allCases),
            route: route,
            timeout: .seconds(12),
            lifetime: .seconds(15 * 60)
        )
        do {
            let result = try await operation(root)
            await access.release(lease)
            return result
        } catch {
            await access.release(lease)
            throw error
        }
    }

    private func rootURL(
        for location: AppearanceSystemLocation,
        route: AccessRoute
    ) async throws -> URL {
        switch location {
        case .springBoard:
            return URL(fileURLWithPath: "/private/var/mobile/Library/SpringBoard", isDirectory: true)
        case .webClips:
            return URL(fileURLWithPath: "/private/var/mobile/Library/WebClips", isDirectory: true)
        case .posterBoardContainer:
            return try await resolveContainer("com.apple.PosterBoard", route: route)
        case .carPlayWallpaperCache:
            let container = try await resolveContainer("com.apple.CarPlayWallpaper", route: route)
            return container.appendingPathComponent(
                "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images",
                isDirectory: true
            )
        case .custom(let path):
            throw AppearanceError.authorizationFailed(String(
                format: NSLocalizedString(
                    "appearance.error.unsupported_custom_location_format", comment: ""),
                path))
        }
    }

    private func resolveContainer(_ identifier: String, route: AccessRoute) async throws -> URL {
        if let containerResolver {
            return try await containerResolver(identifier, route)
        }
        return try await Self.resolveDataContainer(identifier: identifier, route: route)
    }

    private static func resolveDataContainer(identifier: String, route: AccessRoute) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            appearanceContainerResolutionQueue.async {
                // Same bridge discipline as acquisitions: never run a
                // container-manager query concurrently with a grant.
                guard AuthorizedSystemAccess.bridgeSemaphore.wait(timeout: .now() + 20) == .success else {
                    continuation.resume(throwing: AppearanceError.authorizationFailed(
                        NSLocalizedString("appearance.error.bridge_busy", comment: "")))
                    return
                }
                defer { AuthorizedSystemAccess.bridgeSemaphore.signal() }
                var actual = route.bridgeIndex
                var failure: NSError?
                OSMSystemAccessSetDeadline(Date().timeIntervalSince1970 + 12)
                let path = OSMSystemAccessResolveDataContainer(
                    identifier,
                    route.bridgeIndex,
                    &actual,
                    &failure
                )
                OSMSystemAccessSetDeadline(0)
                guard let path else {
                    let reason = failure?.localizedDescription
                        ?? String(
                            format: NSLocalizedString(
                                "appearance.error.no_verified_container_format", comment: ""),
                            identifier)
                    continuation.resume(throwing: AppearanceError.authorizationFailed(reason))
                    return
                }
                continuation.resume(returning: URL(fileURLWithPath: path, isDirectory: true))
            }
        }
    }
}

final class SystemAccessRouteStore: @unchecked Sendable {
    static let shared = SystemAccessRouteStore()

    private let lock = NSLock()
    private let defaults: UserDefaults
    private let key: String
    private var selected: AccessRoute

    init(
        defaults: UserDefaults = .standard,
        key: String = "osmium.systemAccess.route.v1",
        resetBackend: @escaping @Sendable (Date?) -> Void = { OSMSystemAccessResetPreservingBackoff($0) }
    ) {
        self.defaults = defaults
        self.key = key
        var migratedDeadRoute = false
        if let raw = defaults.string(forKey: key), let stored = AccessRoute(rawValue: raw), stored.isSystemRoute {
            // Migrate stored routes that are unavailable on this
            // device (worse_query / container_manager): the picker
            // no longer offers them, so keeping one as the applied
            // route strands the user on a dead backend with a
            // picker selection that matches no tag. hotd0g is the
            // usable backend the draft already proposed.
            if stored == .worseQuery || stored == .containerManager {
                migratedDeadRoute = true
                selected = .hotd0g
                defaults.set(AccessRoute.hotd0g.rawValue, forKey: key)
            } else {
                selected = stored
            }
        } else {
            selected = .auto
        }
        self.resetBackend = resetBackend
        if migratedDeadRoute, defaults === UserDefaults.standard {
            // Migration above rewrote a dead stored route: run
            // the same invalidation a set() switch would, so no
            // grant/probe verdict from the old backend survives.
            // Only the real (standard-defaults) store touches
            // global state, and the bridge reset keeps set()'s
            // semaphore discipline instead of blocking init.
            AncestorGrantCache.shared.removeAll()
            TweakHandleCache.shared.clear()
            PrivilegedProbeCache.shared.clear()
            let reset = resetBackend
            let backoffAtSwitch = OSMSystemAccessBackoffSnapshot()
            DispatchQueue.global(qos: .utility).async {
                guard AuthorizedSystemAccess.bridgeSemaphore
                    .wait(timeout: .now() + 20) == .success else {
                    // Skipped reset must not be silent: stale
                    // backend state may outlive the route switch.
                    SystemLogFile.appendLine(
                        "route reset skipped: bridge busy >20s")
                    return
                }
                reset(backoffAtSwitch)
                AuthorizedSystemAccess.bridgeSemaphore.signal()
            }
        }
    }

    private let resetBackend: @Sendable (Date?) -> Void

    var route: AccessRoute {
        lock.lock()
        defer { lock.unlock() }
        return selected
    }

    func set(_ route: AccessRoute) {
        guard route.isSystemRoute else { return }
        // Unoffered dead routes migrate to hotd0g here too: the
        // picker can never display one thing while the backend
        // runs another.
        let route = (route == .worseQuery || route == .containerManager)
            ? .hotd0g : route
        lock.lock()
        let changed = selected != route
        selected = route
        if changed {
            defaults.set(route.rawValue, forKey: key)
        }
        lock.unlock()
        if changed {
            // Grants/probe verdicts from the old route must not be
            // served under the new one.
            AncestorGrantCache.shared.removeAll()
            TweakHandleCache.shared.clear()
            PrivilegedProbeCache.shared.clear()
            // resetBackend takes the hotd0g lock an in-flight bridge
            // call may hold for minutes; never block the caller
            // (Settings is MainActor) on it. Serialize through the
            // bridge semaphore so reset cannot mutate hotd0g inode
            // globals mid-sweep or clear a backoff armed after the
            // switch; bounded wait, and on timeout skip the reset:
            // resetting unlocked can clear a backoff the new route
            // armed meanwhile (daemon re-hammer). A stale backoff
            // merely delays the new route honestly.
            let reset = resetBackend
            // Snapshot backoff identity NOW: a new-route acquire may
            // win the semaphore first and arm a fresh backoff; the
            // reset must not clear that one (daemon re-hammer).
            let backoffAtSwitch = OSMSystemAccessBackoffSnapshot()
            DispatchQueue.global(qos: .utility).async {
                guard AuthorizedSystemAccess.bridgeSemaphore
                    .wait(timeout: .now() + 20) == .success else {
                    // Skipped reset must not be silent: stale
                    // backend state may outlive the route switch.
                    SystemLogFile.appendLine(
                        "route reset skipped: bridge busy >20s")
                    return
                }
                reset(backoffAtSwitch)
                AuthorizedSystemAccess.bridgeSemaphore.signal()
            }
        }
    }
}

private enum SystemDeviceIdentity {
    @MainActor static var current: String {
        UIDevice.current.identifierForVendor?.uuidString ?? "local-device"
    }
}

actor SystemWalletRootAccess: WalletPassesRootAccess {
    private let access: AuthorizedSystemAccess
    private let routes: SystemAccessRouteStore
    private let deviceID: String
    private var leases: [UUID: any AccessLease] = [:]

    @MainActor init(
        access: AuthorizedSystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        deviceID: String = SystemDeviceIdentity.current
    ) {
        self.access = access
        self.routes = routes
        self.deviceID = deviceID
    }

    func acquireCardsRoot(forWrite: Bool) async throws -> WalletAuthorizedRootLease {
        // Leaf Passes/Cards grant (upstream Facet/Samae pattern): the
        // Library root is the grant the daemon refuses on device, so
        // Wallet must not be bound to it. Serialization + grant cache
        // keep the leaf acquire from failing code -2 under load.
        let lease = try await access.acquire(
            .passes,
            directory: [],
            actions: forWrite ? Set(AccessAction.allCases) : [.list, .read],
            route: routes.route,
            timeout: .seconds(12),
            lifetime: .seconds(15 * 60)
        )
        let root = WalletAuthorizedRootLease(
            cardsRootURL: lease.workspaceRootURL,
            passesRootURL: lease.workspaceRootURL.deletingLastPathComponent(),
            origin: .systemPassesRoot(backend: lease.route.rawValue),
            deviceID: deviceID
        )
        guard WalletCacheConstants.isSystemPassesCardsPath(root.cardsRootURL.path) else {
            await lease.close()
            throw WalletError.capabilityUnavailable(
                .backendUnavailable(detail: NSLocalizedString(
                    "wallet.error.not_real_cards_directory", comment: ""))
            )
        }
        leases[root.id] = lease
        return root
    }

    func releaseCardsRoot(_ lease: WalletAuthorizedRootLease) async {
        guard let active = leases.removeValue(forKey: lease.id) else { return }
        await active.close()
    }
}

/// Cached sandbox-extension handles for synchronous tweak leases,
/// keyed by target path + route. Bounded by the small set of tweak
/// targets (Library ancestor, MobileGestalt file, ...).
final class TweakHandleCache: @unchecked Sendable {
    static let shared = TweakHandleCache()
    private struct Entry {
        var handle: Int64
        var refs: Int
        var expiresAt: ContinuousClock.Instant
        var stale: Bool
    }
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var failures: [String: (error: Error, expiresAt: ContinuousClock.Instant)] = [:]
    private var mgStrikes: [String: ContinuousClock.Instant] = [:]
    private var generation = 0
    /// Handles are re-acquired after this instead of being trusted
    /// for the process lifetime (dead extension detection).
    static let ttl: Duration = .seconds(600)

    func clear() {
        lock.lock()
        generation += 1
        var toRelease: [Int64] = []
        for key in Array(entries.keys) {
            guard var entry = entries[key] else { continue }
            if entry.refs <= 0 {
                toRelease.append(entry.handle)
                entries.removeValue(forKey: key)
            } else {
                // In use: mark stale, release when last ref drops.
                entry.stale = true
                entries[key] = entry
            }
        }
        failures.removeAll()
        mgStrikes.removeAll()
        lock.unlock()
        for handle in toRelease { OSMSystemAccessRelease(handle) }
    }

    /// Drops one reference taken by `handle(path:route:)`.
    func release(handle: Int64) {
        lock.lock()
        var toRelease: Int64?
        for key in Array(entries.keys) where entries[key]?.handle == handle {
            guard var entry = entries[key] else { continue }
            entry.refs = max(0, entry.refs - 1)
            if entry.refs == 0, entry.stale || entry.expiresAt <= ContinuousClock.now {
                toRelease = entry.handle
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
            break
        }
        lock.unlock()
        if let toRelease { OSMSystemAccessRelease(toRelease) }
    }

    /// Marks a cached handle dead (op failed under it): next
    /// checkout re-acquires instead of trusting it until TTL.
    /// In-use refs keep it alive until their release.
    func evict(handle: Int64) {
        lock.lock()
        var toRelease: Int64?
        for key in Array(entries.keys) where entries[key]?.handle == handle {
            guard var entry = entries[key] else { continue }
            // Negative-cache the refusal (ancestor cache shape):
            // evict alone re-acquires from the daemon next checkout
            // and fails the same way, forever.
            if !key.contains("|stale|") {
                if failures.count > 32 { failures.removeAll() }
                failures[key] = (SystemAccessError.permissionDenied,
                    ContinuousClock.now.advanced(by: .seconds(5)))
            }
            entry.stale = true
            if entry.refs <= 0 {
                toRelease = entry.handle
                entries.removeValue(forKey: key)
            } else {
                entries[key] = entry
            }
            break
        }
        lock.unlock()
        if let toRelease { OSMSystemAccessRelease(toRelease) }
    }

    /// Serializes cache-miss acquisitions: concurrent checkouts of
    /// the same path otherwise each queue on the bridge semaphore
    /// and each hit the daemon (failure stampede — the negative
    /// cache is only written by the first finisher). The bridge
    /// semaphore already serializes daemon calls globally, so this
    /// lock adds no new blocking beyond rechecking the cache.
    private let missLock = NSLock()

    func handle(path: String, route: AccessRoute) throws -> Int64 {
        let key = path + "|" + route.rawValue
        lock.lock()
        let gen = generation
        if var entry = entries[key], !entry.stale,
           entry.expiresAt > ContinuousClock.now {
            entry.refs += 1
            entries[key] = entry
            lock.unlock()
            return entry.handle
        }
        if let failure = failures[key], failure.expiresAt > ContinuousClock.now {
            lock.unlock()
            throw failure.error
        }
        lock.unlock()
        // Bounded: behind a zombie bridge call an unbounded miss
        // lock piles every tweak actor on the cooperative pool.
        // One shared 20s budget for miss-lock queue + acquire:
        // stacking 20s + 12s can pin a thread ~32s (watchdog).
        let budgetDeadline = ContinuousClock.now.advanced(by: .seconds(20))
        guard missLock.lock(before: Date().addingTimeInterval(12)) else {
            throw SystemAccessError.timedOut
        }
        defer { missLock.unlock() }
        // Recheck after the miss lock: a concurrent checkout may
        // have filled the entry or recorded the failure meanwhile.
        lock.lock()
        if var entry = entries[key], !entry.stale,
           entry.expiresAt > ContinuousClock.now {
            entry.refs += 1
            entries[key] = entry
            lock.unlock()
            return entry.handle
        }
        if let failure = failures[key], failure.expiresAt > ContinuousClock.now {
            lock.unlock()
            throw failure.error
        }
        lock.unlock()
        let acquired: Int64
        do {
            // One 12s budget for semaphore wait + bridge loops, so a
            // sync lease cannot block its thread ~40s.
            acquired = try AuthorizedSystemAccess.acquireExtension(
                path: path, route: route,
                deadline: budgetDeadline).handle
        } catch {
            let isTimeout = (error as? SystemAccessError) == .timedOut
            if !isTimeout {
                lock.lock()
                // Route switched mid-acquire: don't repopulate the
                // cleared failure cache with an old-route verdict.
                if gen != generation { lock.unlock(); throw error }
                // MG two-strike, same as AncestorGrantCache.
                var cacheFailure = true
                if path.contains("mobilegestaltcache") {
                    if let strike = mgStrikes[key], strike > ContinuousClock.now {
                        mgStrikes.removeValue(forKey: key)
                    } else {
                        mgStrikes[key] = ContinuousClock.now.advanced(by: .seconds(5))
                        cacheFailure = false
                    }
                }
                if cacheFailure {
                    if failures.count > 32 { failures.removeAll() }
                    failures[key] = (error, ContinuousClock.now.advanced(by: .seconds(5)))
                }
                lock.unlock()
            }
            throw error
        }
        lock.lock()
        if gen != generation {
            // Route switched mid-acquire: do not insert old-route
            // handle; hand it out stale with one ref so release
            // frees it. Track under a unique key.
            let staleKey = key + "|stale|" + UUID().uuidString
            entries[staleKey] = Entry(
                handle: acquired, refs: 1,
                expiresAt: ContinuousClock.now.advanced(by: Self.ttl), stale: true)
            lock.unlock()
            return acquired
        }
        if var existing = entries[key], !existing.stale,
           existing.expiresAt > ContinuousClock.now {
            existing.refs += 1
            entries[key] = existing
            lock.unlock()
            OSMSystemAccessRelease(acquired)
            return existing.handle
        }
        var evicted: [Int64] = []
        if entries.count >= 32 {
            for evictKey in Array(entries.keys) where entries.count >= 32 {
                guard let entry = entries[evictKey], entry.refs <= 0 else { continue }
                evicted.append(entry.handle)
                entries.removeValue(forKey: evictKey)
            }
        }
        if let replaced = entries[key], replaced.refs <= 0 {
            evicted.append(replaced.handle)
        } else if var replaced = entries[key] {
            replaced.stale = true
            entries[key + "|stale|" + UUID().uuidString] = replaced
        }
        entries[key] = Entry(
            handle: acquired, refs: 1,
            expiresAt: ContinuousClock.now.advanced(by: Self.ttl), stale: false)
        lock.unlock()
        for handle in evicted { OSMSystemAccessRelease(handle) }
        return acquired
    }
}

struct LiveSystemTweakAccessProvider: SystemTweakAccessProvider {
    let routes: SystemAccessRouteStore
    let deviceID: String

    @MainActor init(
        routes: SystemAccessRouteStore = .shared,
        deviceID: String = SystemDeviceIdentity.current
    ) {
        self.routes = routes
        self.deviceID = deviceID
    }

    /// Directory whose sandbox extension covers `url`, for targets where a
    /// file-level grant is refused or resolves to the wrong place on device
    /// (Library/Preferences plists via LocalStorage fid) and where atomic
    /// replace needs to create its staging file in the parent anyway.
    /// The MobileGestalt file keeps its exact path: its dedicated race
    /// channel is keyed to the file. Everything else is unchanged.
    static func acquireTargetPath(for url: URL) -> String {
        // Canonicalize the /var <-> /private/var alias before matching:
        // callers pass /private/var/... paths, and whether
        // `standardizedFileURL` folds them down to /var/... depends on
        // the environment, so matching only the folded spelling silently
        // misses the ancestor grant and falls back to the leaf file.
        let path = WalletCacheConstants.canonicalVarPath(
            url.standardizedFileURL.path)
        // Upstream tools (Facet/Samae/WQFiles) grant the Library root:
        // iOS refuses leaf grants for Library/Preferences and
        // Library/SpringBoard while the Library grant covers them.
        let librarySubdirectories = [
            "/private/var/mobile/Library/Preferences",
            "/private/var/mobile/Library/SpringBoard",
            "/private/var/mobile/Library/FrontBoard"
        ]
        for directory in librarySubdirectories where path.hasPrefix(directory + "/") {
            return "/private/var/mobile/Library"
        }
        return url.path
    }

    var lease: AuthorizedAccessLease {
        AuthorizedAccessLease(
            acquire: { [routes] url in
                // Process-wide handle cache (upstream Facet/Samae never
                // release grants): one daemon acquire per target path
                // instead of one per executor step. The bridge
                // semaphore still serializes the first acquire.
                try TweakHandleCache.shared.handle(
                    path: Self.acquireTargetPath(for: url), route: routes.route)
            },
            release: { handle in TweakHandleCache.shared.release(handle: handle) },
            invalidate: { handle in TweakHandleCache.shared.evict(handle: handle) }
        )
    }

    var preferencesDirectory: URL {
        URL(fileURLWithPath: "/private/var/mobile/Library/Preferences", isDirectory: true)
    }

    var springBoardDirectory: URL {
        URL(fileURLWithPath: "/private/var/mobile/Library/SpringBoard", isDirectory: true)
    }

    var badgeDatabase: URL {
        URL(fileURLWithPath: BadgeRepository.defaultDatabasePath)
    }

    var gestaltFile: URL {
        URL(fileURLWithPath: GestaltKeys.defaultDevicePath)
    }
}

/// Real app-container root provider. Acquires a sandbox-extension lease for
/// each container root through the existing SystemAccess engine and holds the
/// leases for the grant's lifetime, so plain path access by the app engines
/// is covered by the consumed extensions (same pattern as the appearance
/// authorizer). Roots are independently optional and each outcome is
/// carried on the grant; acquisition only fails when every root refuses,
/// so a partial grant never masquerades as an empty catalog.
actor SystemAppRootAccessProvider: AppRootAccessProvider {
    private let access: any SystemAccess
    private let routes: SystemAccessRouteStore
    private let roots: AppContainerRoots
    /// Non-retaining ancestor-coverage peek: would acquiring
    /// this path be cache-served with no daemon ask? Injected
    /// so tests can model warm/cold cache deterministically
    /// instead of depending on the shared cache's contents.
    private let grantCoverage: @Sendable (String, AccessRoute) -> Bool
    private var heldLeases: [ObjectIdentifier: [any AccessLease]] = [:]

    @MainActor init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        roots: AppContainerRoots? = nil,
        deviceID: String = SystemDeviceIdentity.current,
        grantCoverage: @escaping @Sendable (String, AccessRoute) -> Bool = {
            AncestorGrantCache.shared.hasGrantCovering(path: $0, route: $1)
        }
    ) {
        self.access = access
        self.routes = routes
        self.roots = roots ?? AppContainerRoots(deviceID: deviceID)
        self.grantCoverage = grantCoverage
    }

    func acquireAppRoots() async throws -> AppAuthorizedRootGrant {
        let route = routes.route
        var leases: [any AccessLease] = []
        // Only roots the engines actually walk: App Data (cleaner,
        // catalog, backup) and App Groups (InstanceResolver matches
        // group containers and finds the LiveContainer shared group
        // by plain path under this lease, so it is not unused; the
        // lease is exposed on the grant as appGroupLease).
        // Plug-ins containers are
        // never in the cleaner instance set (includeExtensions is
        // false) and acquiring that root only burned the daemon
        // and produced a -2 note that read as a scan failure
        // (device 2026-12-27); the Bundle root is structurally
        // refused as a whole and bundle paths come from the
        // LaunchServices store, not a root lease.
        // Identity keys off the enum case, never the display
        // string; the name carried on root states is localized
        // presentation for cleaner notes.
        enum RootKind {
            case appData, appGroups
            var displayName: String {
                switch self {
                case .appData:
                    return NSLocalizedString(
                        "files.locations.app_data_containers", comment: "")
                case .appGroups:
                    return NSLocalizedString(
                        "files.locations.app_group_containers", comment: "")
                }
            }
        }
        let namedRoots: [(kind: RootKind, path: String)] = [
            (.appData, roots.applicationDataRoot),
            (.appGroups, roots.appGroupRoot)
        ]
        var rootStates: [AppRootAccessState] = []
        var appDataLease: (any AccessLease)?
        var appGroupLease: (any AccessLease)?
        // Med2: a transient acquisition failure (bridge busy /
        // VoiceShortcuts not answering, -2; timeout; daemon load
        // -6/-44) means the daemon cannot answer right now:
        // acquiring the remaining roots (and CrashReporter below)
        // this round only hammers it. Remaining roots are
        // reported not granted with the transient reason — no
        // verdict, not a hard denial — without an acquisition.
        // Hard refusals (EPERM etc.) continue to the next root
        // as before. A transient list failure after a landed
        // grant stops the round too (Grok R2 Med4): list() goes
        // through the same bridge, so -2/timeout there is the
        // same not-answering daemon, grant or no grant.
        var transientStopReason: String?
        // 0.3.7: hold the Containers parent grant first. Device
        // 2026-12-28: the Data/Application root token lists the
        // 419 container directories but does not cover their
        // contents — every container's identity read failed and
        // the cleaner checked 0. The proven upstream pattern
        // grants /private/var/mobile/Containers once; that
        // subtree token covers Data/Application and
        // Shared/AppGroup children, and the root acquires below
        // are then served from the ancestor cache with no extra
        // daemon asks. Any parent failure falls back to the
        // per-root acquires (0.3.8).
        let containersParent = "/private/var/mobile/Containers"
        if roots.applicationDataRoot.hasPrefix(containersParent + "/"),
           roots.appGroupRoot.hasPrefix(containersParent + "/") {
            do {
                let parentLease = try await acquireRoot(
                    containersParent, route: route)
                leases.append(parentLease)
            } catch is CancellationError {
                for lease in leases.reversed() { await lease.close() }
                throw CancellationError()
            } catch {
                // 0.3.8: the parent grant is speculative. A
                // hard refusal must not stop the round:
                // per-root acquires below are the designed
                // fallback. A transient failure is different
                // (Gemini R2 P3-2): swallowing it made cold
                // roots re-ask a not-answering daemon (double
                // timeout) and drift the headline code from
                // the parent's -2/-6 to backoff -10. Record
                // it as the transient stop; cache-covered
                // roots below still proceed with no daemon
                // ask, preserving the per-root fallback.
                if PrivilegedAccessModel.isTransient(error) {
                    transientStopReason = error.localizedDescription
                }
            }
        }
        for root in namedRoots {
            if let transientStopReason,
               !grantCoverage(root.path, route) {
                rootStates.append(AppRootAccessState(
                    name: root.kind.displayName, path: root.path, granted: false,
                    reason: transientStopReason
                ))
                continue
            }
            do {
                let lease = try await acquireRoot(root.path, route: route)
                do {
                    // A lease alone does not prove the root is
                    // listable; claim granted only after listing.
                    _ = try await lease.list()
                } catch {
                    await lease.close()
                    throw error
                }
                leases.append(lease)
                if root.kind == .appData { appDataLease = lease }
                if root.kind == .appGroups { appGroupLease = lease }
                rootStates.append(AppRootAccessState(
                    name: root.kind.displayName, path: root.path, granted: true
                ))
            } catch is CancellationError {
                // Cancellation is not a per-root denial: close
                // what was granted and stop acquiring instead of
                // hammering the remaining roots.
                for lease in leases.reversed() { await lease.close() }
                throw CancellationError()
            } catch {
                rootStates.append(AppRootAccessState(
                    name: root.kind.displayName, path: root.path, granted: false,
                    reason: error.localizedDescription
                ))
                if PrivilegedAccessModel.isTransient(error) {
                    transientStopReason = error.localizedDescription
                }
            }
        }
        guard rootStates.contains(where: \.granted) else {
            // Close what was held (the Containers parent
            // lease above all) before throwing (audit G5/A3).
            for lease in leases.reversed() { await lease.close() }
            let reasons = rootStates.compactMap { state in
                state.reason.map { "\(state.name): \($0)" }
            }.joined(separator: "; ")
            throw AppRootAccessError.denied(reasons)
        }
        // Crash logs: try the leaf directory first, then the Library
        // ancestor grant iOS accepts for refused Library leaves. The
        // directory is listed before availability is claimed; a lease
        // alone does not prove the CrashReporter directory is readable.
        // Failure is reported on the grant so the Cleaner can disable
        // its toggle with a reason instead of scanning nothing.
        var crashLogPaths: [String] = []
        var crashLogUnavailableReason: String?
        var crashLogLease: (any AccessLease)?
        var crashLogLeafLease: (any AccessLease)?
        if let transientStopReason,
           !grantCoverage(AppCrashLogLocation.directoryPath, route),
           !grantCoverage(AppCrashLogLocation.libraryRootPath, route) {
            // Med2: no CrashReporter acquisition this round
            // either; report it unavailable with the same
            // transient reason instead of asking again.
            // Cache-covered crash logs still proceed, same
            // as the two container roots above: serving
            // them asks the daemon nothing.
            crashLogUnavailableReason = transientStopReason
        } else {
            do {
                let lease = try await acquireRoot(AppCrashLogLocation.directoryPath, route: route)
                do {
                    _ = try await lease.list()
                    leases.append(lease)
                    crashLogLease = lease
                    crashLogLeafLease = lease
                    crashLogPaths = [AppCrashLogLocation.directoryPath]
                } catch {
                    await lease.close()
                    throw error
                }
            } catch is CancellationError {
                for lease in leases.reversed() { await lease.close() }
                throw CancellationError()
            } catch {
                // Bridge-busy (-2) or timeout, at acquire OR at
                // the list after a landed grant (Grok R2 Med4):
                // the daemon did not answer; immediately
                // acquiring the Library ancestor only queues
                // behind it and hammers the daemon. Report crash
                // logs unavailable instead of falling back. A
                // refusal the daemon did answer (-6/-44/EPERM)
                // keeps the designed ancestor fallback: refused
                // Library leaves grant there.
                if Self.isBridgeBusy(error) {
                    crashLogUnavailableReason = error.localizedDescription
                } else {
                    do {
                        let lease = try await acquireRoot(AppCrashLogLocation.libraryRootPath, route: route)
                        do {
                            // Verify through the lease descriptor, not a
                            // plain path the extension may not cover.
                            let child = try await lease.childLease(
                                directory: ["Logs", "CrashReporter"])
                            do {
                                _ = try await child.list()
                            } catch {
                                await child.close()
                                throw error
                            }
                            await child.close()
                            leases.append(lease)
                            crashLogLease = lease
                            crashLogPaths = [AppCrashLogLocation.directoryPath]
                        } catch {
                            await lease.close()
                            throw error
                        }
                    } catch is CancellationError {
                        for lease in leases.reversed() { await lease.close() }
                        throw CancellationError()
                    } catch {
                        crashLogUnavailableReason = error.localizedDescription
                    }
                }
            }
        }
        let containerAccess = LeasedContainerAccess()
        heldLeases[ObjectIdentifier(containerAccess)] = leases
        var grant = AppAuthorizedRootGrant(
            roots: roots,
            access: containerAccess,
            crashLogPaths: crashLogPaths,
            protectedSystemPrefixes: AppCrashLogLocation.protectedSystemPrefixes,
            crashLogUnavailableReason: crashLogUnavailableReason,
            rootStates: rootStates
        )
        grant.appDataLease = appDataLease
        grant.appGroupLease = appGroupLease
        grant.crashLogLease = crashLogLease
        grant.crashLogLeafLease = crashLogLeafLease
        return grant
    }

    func releaseAppRoots(_ grant: AppAuthorizedRootGrant) async {
        guard let containerAccess = grant.access as? LeasedContainerAccess,
              let leases = heldLeases.removeValue(forKey: ObjectIdentifier(containerAccess))
        else { return }
        // Children before the Containers parent lease they
        // were served from (audit R2).
        for lease in leases.reversed() {
            await lease.close()
        }
    }

    /// Code -2 is the bridge-busy refusal: another acquisition
    /// is already in flight on the serialized bridge, or
    /// VoiceShortcuts did not answer under load. An acquire
    /// timeout is the same not-answering shape, and descriptor
    /// exhaustion (EMFILE/ENFILE) likewise gives the ancestor
    /// fallback nothing to work with.
    private static func isBridgeBusy(_ error: Error) -> Bool {
        if case .timedOut = error as? SystemAccessError {
            return true
        }
        if case .acquisitionFailed(_, let code, _) =
            error as? SystemAccessError {
            return code == -2 || code == -6 || code == -10
        }
        if case .posix(let code) = error as? SystemAccessError {
            return code == EMFILE || code == ENFILE
        }
        return false
    }

    private func acquireRoot(_ path: String, route: AccessRoute) async throws -> any AccessLease {
        try await access.acquire(
            .privateDirectory(path),
            directory: [],
            actions: Set(AccessAction.allCases),
            route: route,
            timeout: .seconds(12),
            lifetime: .seconds(15 * 60)
        )
    }
}

/// Identity-bearing wrapper so the provider can pair a grant with its leases
/// on release. Enumeration itself is plain path access under the held leases.
private final class LeasedContainerAccess: AppContainerAccessProtocol, @unchecked Sendable {
    private let base = DirectPosixContainerAccess()

    func ensureAccess(to path: String) -> Bool {
        base.ensureAccess(to: path)
    }

    func listContainerPaths(in rootPath: String) -> [String] {
        base.listContainerPaths(in: rootPath)
    }
}
