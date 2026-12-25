import Foundation
import UIKit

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
