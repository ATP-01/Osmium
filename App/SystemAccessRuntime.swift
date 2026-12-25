import Dispatch
import Foundation
import UIKit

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
    private let containerResolver: ContainerResolver

    init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        containerResolver: ContainerResolver? = nil
    ) {
        self.access = access
        self.routes = routes
        self.containerResolver = containerResolver ?? { identifier, route in
            try await Self.resolveDataContainer(identifier: identifier, route: route)
        }
    }

    func withAuthorizedRoot<T: Sendable>(
        for location: AppearanceSystemLocation,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T {
        let route = routes.route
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
            return try await containerResolver("com.apple.PosterBoard", route)
        case .carPlayWallpaperCache:
            let container = try await containerResolver("com.apple.CarPlayWallpaper", route)
            return container.appendingPathComponent(
                "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images",
                isDirectory: true
            )
        case .custom(let path):
            throw AppearanceError.authorizationFailed("Unsupported custom system location: \(path)")
        }
    }

    private static func resolveDataContainer(identifier: String, route: AccessRoute) async throws -> URL {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, any Error>) in
            appearanceContainerResolutionQueue.async {
                var actual = route.bridgeIndex
                var failure: NSError?
                let path = OSMSystemAccessResolveDataContainer(
                    identifier,
                    route.bridgeIndex,
                    &actual,
                    &failure
                )
                guard let path else {
                    let reason = failure?.localizedDescription
                        ?? "No verified data container was found for \(identifier)."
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
        resetBackend: @escaping @Sendable () -> Void = { OSMSystemAccessReset() }
    ) {
        self.defaults = defaults
        self.key = key
        if let raw = defaults.string(forKey: key), let stored = AccessRoute(rawValue: raw), stored.isSystemRoute {
            selected = stored
        } else {
            selected = .auto
        }
        self.resetBackend = resetBackend
    }

    private let resetBackend: @Sendable () -> Void

    var route: AccessRoute {
        lock.lock()
        defer { lock.unlock() }
        return selected
    }

    func set(_ route: AccessRoute) {
        guard route.isSystemRoute else { return }
        lock.lock()
        let changed = selected != route
        selected = route
        if changed {
            defaults.set(route.rawValue, forKey: key)
        }
        lock.unlock()
        if changed {
            resetBackend()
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
                .backendUnavailable(detail: "SystemAccess did not open the real Wallet Cards directory.")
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
                let route = routes.route
                var actual = route.bridgeIndex
                var failure: NSError?
                let handle = OSMSystemAccessAcquire(
                    Self.acquireTargetPath(for: url), route.bridgeIndex, &actual, &failure)
                guard handle >= 0 else {
                    throw AuthorizedSystemAccess.mapFailure(handle: handle, actualRoute: actual, error: failure)
                }
                return handle
            },
            release: { OSMSystemAccessRelease($0) }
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
    private var heldLeases: [ObjectIdentifier: [any AccessLease]] = [:]

    @MainActor init(
        access: any SystemAccess = AuthorizedSystemAccess(),
        routes: SystemAccessRouteStore = .shared,
        roots: AppContainerRoots? = nil,
        deviceID: String = SystemDeviceIdentity.current
    ) {
        self.access = access
        self.routes = routes
        self.roots = roots ?? AppContainerRoots(deviceID: deviceID)
    }

    func acquireAppRoots() async throws -> AppAuthorizedRootGrant {
        let route = routes.route
        var leases: [any AccessLease] = []
        // Roots are independently optional: a refused application-data
        // root must not discard a granted bundle/app-group root, and
        // every refusal is carried on the grant with its reason.
        let namedRoots: [(name: String, path: String)] = [
            ("App Data", roots.applicationDataRoot),
            ("Plug-ins", roots.pluginDataRoot),
            ("App Groups", roots.appGroupRoot),
            ("App Bundles", roots.bundleRoot)
        ]
        var rootStates: [AppRootAccessState] = []
        for root in namedRoots {
            do {
                leases.append(try await acquireRoot(root.path, route: route))
                rootStates.append(AppRootAccessState(
                    name: root.name, path: root.path, granted: true
                ))
            } catch {
                rootStates.append(AppRootAccessState(
                    name: root.name, path: root.path, granted: false,
                    reason: error.localizedDescription
                ))
            }
        }
        guard rootStates.contains(where: \.granted) else {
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
        do {
            let lease = try await acquireRoot(AppCrashLogLocation.directoryPath, route: route)
            do {
                _ = try await lease.list()
                leases.append(lease)
                crashLogPaths = [AppCrashLogLocation.directoryPath]
            } catch {
                await lease.close()
                throw error
            }
        } catch {
            do {
                let lease = try await acquireRoot(AppCrashLogLocation.libraryRootPath, route: route)
                do {
                    _ = try FileManager.default.contentsOfDirectory(
                        atPath: AppCrashLogLocation.directoryPath
                    )
                    leases.append(lease)
                    crashLogPaths = [AppCrashLogLocation.directoryPath]
                } catch {
                    await lease.close()
                    throw error
                }
            } catch {
                crashLogUnavailableReason = error.localizedDescription
            }
        }
        let containerAccess = LeasedContainerAccess()
        heldLeases[ObjectIdentifier(containerAccess)] = leases
        return AppAuthorizedRootGrant(
            roots: roots,
            access: containerAccess,
            crashLogPaths: crashLogPaths,
            protectedSystemPrefixes: AppCrashLogLocation.protectedSystemPrefixes,
            crashLogUnavailableReason: crashLogUnavailableReason,
            rootStates: rootStates
        )
    }

    func releaseAppRoots(_ grant: AppAuthorizedRootGrant) async {
        guard let containerAccess = grant.access as? LeasedContainerAccess,
              let leases = heldLeases.removeValue(forKey: ObjectIdentifier(containerAccess))
        else { return }
        for lease in leases {
            await lease.close()
        }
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
