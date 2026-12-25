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
        let lease = try await access.acquire(
            .privateDirectory(root.path),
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
        guard root.cardsRootURL.path == WalletCacheConstants.systemPassesCardsPath else {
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

    var lease: AuthorizedAccessLease {
        AuthorizedAccessLease(
            acquire: { [routes] url in
                let route = routes.route
                var actual = route.bridgeIndex
                var failure: NSError?
                let handle = OSMSystemAccessAcquire(url.path, route.bridgeIndex, &actual, &failure)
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
