import Foundation
import XCTest
@testable import Osmium

private actor AppearanceAccessSpy: SystemAccess {
    struct Acquisition: Sendable {
        let target: AccessTarget
        let actions: Set<AccessAction>
        let route: AccessRoute
    }

    let root: URL
    private(set) var acquisitions: [Acquisition] = []
    private(set) var leases: [DirectoryWorkspace] = []
    private(set) var releaseCount = 0

    init(root: URL) {
        self.root = root
    }

    func acquire(
        _ target: AccessTarget,
        directory: [String],
        actions: Set<AccessAction>,
        route: AccessRoute,
        timeout: Duration,
        lifetime: Duration
    ) async throws -> any AccessLease {
        acquisitions.append(Acquisition(target: target, actions: actions, route: route))
        let grant = try DirectoryGrant(source: route, url: root, directory: directory)
        let lease = DirectoryWorkspace(grant: grant, actions: actions, lifetime: lifetime)
        await lease.scheduleExpiry()
        leases.append(lease)
        return lease
    }

    func release(_ lease: any AccessLease) async {
        releaseCount += 1
        await lease.close()
    }
}

private actor AppearanceContainerResolverSpy {
    let container: URL
    private(set) var calls: [(identifier: String, route: AccessRoute)] = []

    init(container: URL) {
        self.container = container
    }

    func resolve(identifier: String, route: AccessRoute) -> URL {
        calls.append((identifier, route))
        return container
    }
}

private enum AppearanceRuntimeTestError: Error {
    case expected
}

final class SystemAccessRuntimeTests: XCTestCase {
    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "SystemAccessRuntimeTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    func testRouteStorePersistsSystemRoutesOnly() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let key = "route"
        let store = SystemAccessRouteStore(defaults: defaults, key: key, resetBackend: {})
        XCTAssertEqual(store.route, .auto)

        store.set(.worseQuery)
        XCTAssertEqual(store.route, .worseQuery)
        XCTAssertEqual(defaults.string(forKey: key), AccessRoute.worseQuery.rawValue)
        store.set(.appGroup)
        XCTAssertEqual(store.route, .worseQuery)

        let restored = SystemAccessRouteStore(defaults: defaults, key: key, resetBackend: {})
        XCTAssertEqual(restored.route, .worseQuery)
    }

    func testPrivateDirectoriesResolveWithoutSandboxSubstitution() throws {
        let resolved = try AuthorizedSystemAccess.resolve(
            .privateDirectory("/private/var/mobile/Library"),
            route: .hotd0g
        )
        XCTAssertEqual(resolved.0, .hotd0g)
        XCTAssertEqual(resolved.1.path, "/private/var/mobile/Library")
        XCTAssertTrue(AccessTarget.privateDirectory("/private/var/mobile/Library").requiresSandboxExtension)

        for path in ["relative/path", "/private/var/../tmp", "/private/var//mobile", "/private/var/mobile/\0"] {
            XCTAssertThrowsError(
                try AuthorizedSystemAccess.resolve(.privateDirectory(path), route: .auto),
                "accepted \(path.debugDescription)"
            )
        }
        XCTAssertThrowsError(
            try AuthorizedSystemAccess.resolve(.privateDirectory("/private/var/mobile"), route: .appGroup)
        )
    }

    func testContainerResolverRejectsInvalidIdentifiersBeforeAccess() {
        var actual = AccessRoute.auto.bridgeIndex
        var failure: NSError?
        let path = OSMSystemAccessResolveDataContainer(
            "../PosterBoard",
            AccessRoute.auto.bridgeIndex,
            &actual,
            &failure
        )
        XCTAssertNil(path)
        XCTAssertEqual(failure?.domain, SystemAccessDiagnostics.errorDomain)
    }

    @MainActor
    func testRouteDraftApplyAndDiscard() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: {})
        let model = SystemAccessViewModel(routes: store)
        XCTAssertFalse(model.dirty)

        model.draftRoute = .hotd0g
        XCTAssertTrue(model.canApply)
        model.applyRoute()
        XCTAssertEqual(store.route, .hotd0g)
        XCTAssertFalse(model.dirty)
        XCTAssertNotNil(model.message)

        model.draftRoute = .worseQuery
        model.discardRouteChange()
        XCTAssertEqual(model.draftRoute, .hotd0g)
        XCTAssertFalse(model.dirty)
    }

    @MainActor
    func testActiveTasksBlockRouteChange() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: {})
        let model = SystemAccessViewModel(routes: store, hasActiveTasks: { true })
        model.draftRoute = .containerManager
        model.applyRoute()
        XCTAssertEqual(store.route, .auto)
        XCTAssertTrue(model.dirty)
        XCTAssertNotNil(model.errorMessage)
    }

    @MainActor
    func testProbeUsesRealDirectoryLeaseAndIndependentState() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("SystemAccessRuntimeTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("fixture".utf8).write(to: root.appendingPathComponent("entry.txt"))

        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: {})
        let model = SystemAccessViewModel(routes: store)
        await model.probe(.selectedDirectory(root), for: .systemGroup)

        let result = try XCTUnwrap(model.results[.systemGroup])
        XCTAssertTrue(result.succeeded, result.errorMessage ?? "")
        XCTAssertEqual(result.route, .selectedDirectory)
        XCTAssertEqual(result.entryCount, 1)
        XCTAssertEqual(result.capabilities[.list], .verified)
        XCTAssertFalse(model.isProbing)
        XCTAssertNil(model.activeProbe)
    }

    @MainActor
    func testLiveSystemTweakProviderUsesVerifiedSystemLocations() throws {
        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: {})
        let provider = LiveSystemTweakAccessProvider(routes: store, deviceID: "test-device")
        XCTAssertEqual(provider.preferencesDirectory.path, "/private/var/mobile/Library/Preferences")
        XCTAssertEqual(provider.springBoardDirectory.path, "/private/var/mobile/Library/SpringBoard")
        XCTAssertEqual(provider.badgeDatabase.path, BadgeRepository.defaultDatabasePath)
        XCTAssertEqual(provider.gestaltFile.path, GestaltKeys.defaultDevicePath)
        XCTAssertEqual(provider.deviceID, "test-device")
    }

    func testAppearanceAuthorizerUsesRealRootsAndReleasesEveryLease() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppearanceAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let routes = SystemAccessRouteStore(defaults: defaults, key: "route", resetBackend: {})
        routes.set(.worseQuery)
        let access = AppearanceAccessSpy(root: temporaryRoot)
        let container = URL(
            fileURLWithPath: "/private/var/mobile/Containers/Data/Application/\(UUID().uuidString)",
            isDirectory: true
        )
        let resolver = AppearanceContainerResolverSpy(container: container)
        let authorizer = SystemAppearanceLocationAuthorizer(
            access: access,
            routes: routes,
            containerResolver: { identifier, route in
                await resolver.resolve(identifier: identifier, route: route)
            }
        )

        let springBoard = try await authorizer.withAuthorizedRoot(for: .springBoard) { $0.path }
        let webClips = try await authorizer.withAuthorizedRoot(for: .webClips) { $0.path }
        let posterBoard = try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { $0.path }
        let carPlay = try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { $0.path }

        XCTAssertEqual(springBoard, "/private/var/mobile/Library/SpringBoard")
        XCTAssertEqual(webClips, "/private/var/mobile/Library/WebClips")
        XCTAssertEqual(posterBoard, container.path)
        XCTAssertEqual(
            carPlay,
            container.appendingPathComponent(
                "Library/Caches/MappedImageCache/com.apple.CarPlayApp.wallpaper-images",
                isDirectory: true
            ).path
        )

        do {
            _ = try await authorizer.withAuthorizedRoot(for: .custom("relative/path")) { $0.path }
            XCTFail("An unsupported custom location must not acquire a sandbox substitute")
        } catch {
            XCTAssertEqual(
                error as? AppearanceError,
                .authorizationFailed("Unsupported custom system location: relative/path")
            )
        }

        let acquisitions = await access.acquisitions
        let releaseCount = await access.releaseCount
        XCTAssertEqual(acquisitions.count, 4)
        XCTAssertEqual(releaseCount, 4)
        for (acquisition, expectedPath) in zip(acquisitions, [springBoard, webClips, posterBoard, carPlay]) {
            guard case .privateDirectory(let actualPath) = acquisition.target else {
                XCTFail("Appearance authorization must acquire a private system directory")
                continue
            }
            XCTAssertEqual(actualPath, expectedPath)
            XCTAssertEqual(acquisition.actions, Set(AccessAction.allCases))
            XCTAssertEqual(acquisition.route, .worseQuery)
        }

        let resolverCalls = await resolver.calls
        XCTAssertEqual(resolverCalls.map(\.identifier), ["com.apple.PosterBoard", "com.apple.CarPlayWallpaper"])
        XCTAssertEqual(resolverCalls.map(\.route), [.worseQuery, .worseQuery])

        let leases = await access.leases
        for lease in leases {
            do {
                _ = try await lease.list()
                XCTFail("The appearance lease must be closed after its operation")
            } catch {
                XCTAssertEqual(error as? SystemAccessError, .closed)
            }
        }
    }

    func testAppearanceAuthorizerReleasesLeaseAfterOperationFailure() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppearanceAccessFailureTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let (defaults, suite) = try makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let routes = SystemAccessRouteStore(defaults: defaults, key: "route", resetBackend: {})
        let access = AppearanceAccessSpy(root: temporaryRoot)
        let authorizer = SystemAppearanceLocationAuthorizer(access: access, routes: routes)

        do {
            _ = try await authorizer.withAuthorizedRoot(for: .springBoard) { _ -> String in
                throw AppearanceRuntimeTestError.expected
            }
            XCTFail("The operation error must reach the caller")
        } catch {
            guard case AppearanceRuntimeTestError.expected = error else {
                return XCTFail("Unexpected error: \(error)")
            }
        }

        let releaseCount = await access.releaseCount
        XCTAssertEqual(releaseCount, 1)
        let leases = await access.leases
        let lease = try XCTUnwrap(leases.first)
        do {
            _ = try await lease.list()
            XCTFail("The appearance lease must close after an operation failure")
        } catch {
            XCTAssertEqual(error as? SystemAccessError, .closed)
        }
    }
}
