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
    /// Acquisition failures by private-directory target path.
    let failuresByPath: [String: SystemAccessError]
    private(set) var acquisitions: [Acquisition] = []
    private(set) var leases: [DirectoryWorkspace] = []
    private(set) var releaseCount = 0

    init(root: URL, failuresByPath: [String: SystemAccessError] = [:]) {
        self.root = root
        self.failuresByPath = failuresByPath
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
        if case .privateDirectory(let path) = target,
           let failure = failuresByPath[path] {
            throw failure
        }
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
        let store = SystemAccessRouteStore(defaults: defaults, key: key, resetBackend: { _ in })
        XCTAssertEqual(store.route, .auto)

        // Dead routes migrate to hotd0g at set() too: picker and
        // backend can never disagree.
        store.set(.worseQuery)
        XCTAssertEqual(store.route, .hotd0g)
        XCTAssertEqual(defaults.string(forKey: key), AccessRoute.hotd0g.rawValue)
        store.set(.appGroup)
        XCTAssertEqual(store.route, .hotd0g)

        // A stored unavailable route migrates to hotd0g on load
        // (and the migrated value is persisted), instead of
        // stranding the picker on a route it no longer offers.
        defaults.set(AccessRoute.containerManager.rawValue, forKey: key)
        let restored = SystemAccessRouteStore(defaults: defaults, key: key, resetBackend: { _ in })
        XCTAssertEqual(restored.route, .hotd0g)
        XCTAssertEqual(defaults.string(forKey: key), AccessRoute.hotd0g.rawValue)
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
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: { _ in })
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
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: { _ in })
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
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: { _ in })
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
        let store = SystemAccessRouteStore(defaults: defaults, resetBackend: { _ in })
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
        let routes = SystemAccessRouteStore(defaults: defaults, key: "route", resetBackend: { _ in })
        routes.set(.hotd0g)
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
        // The operation still receives the real leaf root (asserted above),
        // but the sandbox-extension lease is deliberately acquired at an
        // ancestor root: iOS refuses SpringBoard/WebClips leaf grants while
        // the Library grant covers them, and both PosterBoard and CarPlay
        // containers live under Data/Application, whose grant covers the
        // container subtree. Acquiring the leaf paths here would regress
        // the on-device ancestor-grant fix.
        let expectedAcquirePaths = [
            "/private/var/mobile/Library",
            "/private/var/mobile/Library",
            "/private/var/mobile/Containers/Data/Application",
            "/private/var/mobile/Containers/Data/Application"
        ]
        for (acquisition, expectedPath) in zip(acquisitions, expectedAcquirePaths) {
            guard case .privateDirectory(let actualPath) = acquisition.target else {
                XCTFail("Appearance authorization must acquire a private system directory")
                continue
            }
            XCTAssertEqual(actualPath, expectedPath)
            XCTAssertEqual(acquisition.actions, Set(AccessAction.allCases))
            XCTAssertEqual(acquisition.route, .hotd0g)
        }

        let resolverCalls = await resolver.calls
        XCTAssertEqual(resolverCalls.map(\.identifier), ["com.apple.PosterBoard", "com.apple.CarPlayWallpaper"])
        XCTAssertEqual(resolverCalls.map(\.route), [.hotd0g, .hotd0g])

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
        let routes = SystemAccessRouteStore(defaults: defaults, key: "route", resetBackend: { _ in })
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

final class WalletCardsPathTests: XCTestCase {
    func testStandardizedCardsPathIsAccepted() {
        // URL.standardizedFileURL folds /private/var down to /var; a genuine
        // hotd0g grant for Passes/Cards must not be rejected for that alias.
        let standardized = URL(
            fileURLWithPath: WalletCacheConstants.systemPassesCardsPath, isDirectory: true
        ).standardizedFileURL.path
        XCTAssertTrue(WalletCacheConstants.isSystemPassesCardsPath(standardized))
        XCTAssertTrue(WalletCacheConstants.isSystemPassesCardsPath(
            WalletCacheConstants.systemPassesCardsPath))
        XCTAssertTrue(WalletCacheConstants.isSystemPassesCardsPath(
            "/var/mobile/Library/Passes/Cards/"))
        XCTAssertFalse(WalletCacheConstants.isSystemPassesCardsPath(
            "/var/mobile/Library/Passes"))
        XCTAssertFalse(WalletCacheConstants.isSystemPassesCardsPath(
            "/private/var/mobile/Containers/Data/Application"))
    }
}

final class SystemAppRootAccessProviderTests: XCTestCase {
    @MainActor
    private func makeProvider(
        failuresByPath: [String: SystemAccessError],
        // Cold cache by default: deterministic regardless of
        // what earlier tests left in the shared grant cache.
        grantCoverage: @escaping @Sendable (String, AccessRoute) -> Bool = { _, _ in false }
    ) throws -> (
        provider: SystemAppRootAccessProvider,
        access: AppearanceAccessSpy,
        roots: AppContainerRoots
    ) {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "AppRootAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: temporaryRoot, withIntermediateDirectories: true)
        let suite = "AppRootAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: temporaryRoot)
            UserDefaults(suiteName: suite)?
                .removePersistentDomain(forName: suite)
        }
        let routes = SystemAccessRouteStore(
            defaults: defaults, key: "route", resetBackend: { _ in })
        let access = AppearanceAccessSpy(
            root: temporaryRoot, failuresByPath: failuresByPath)
        let roots = AppContainerRoots(deviceID: "test-device")
        let provider = SystemAppRootAccessProvider(
            access: access, routes: routes, roots: roots,
            grantCoverage: grantCoverage)
        return (provider, access, roots)
    }

    @MainActor
    private func acquiredPaths(
        _ access: AppearanceAccessSpy
    ) async -> [String] {
        await access.acquisitions.compactMap { acquisition in
            guard case .privateDirectory(let path) = acquisition.target
            else { return nil }
            return path
        }
    }

    @MainActor
    func testAcquireHoldsRootLeasesUntilRelease() async throws {
        let temporaryRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AppRootAccessTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: temporaryRoot) }

        let suite = "AppRootAccessTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let routes = SystemAccessRouteStore(defaults: defaults, key: "route", resetBackend: { _ in })
        let access = AppearanceAccessSpy(root: temporaryRoot)
        let roots = AppContainerRoots(deviceID: "test-device")
        let provider = SystemAppRootAccessProvider(access: access, routes: routes, roots: roots)

        let grant = try await provider.acquireAppRoots()
        XCTAssertEqual(grant.roots, roots)

        let acquisitions = await access.acquisitions
        let acquiredPaths = acquisitions.compactMap { acquisition -> String? in
            guard case .privateDirectory(let path) = acquisition.target else { return nil }
            return path
        }
        // Plug-ins/Bundle roots are never acquired: cleaner never
        // includes extension containers and the Bundle root is
        // structurally ungrantable.
        // 0.3.7: Containers parent grant first (subtree token
        // covers container contents; the Data/Application root
        // token alone did not), then the two roots, then crash
        // logs.
        XCTAssertEqual(acquiredPaths, [
            "/private/var/mobile/Containers",
            roots.applicationDataRoot, roots.appGroupRoot,
            AppCrashLogLocation.directoryPath
        ])
        XCTAssertEqual(grant.rootStates.count, 2)
        XCTAssertEqual(grant.deniedRoots.map(\.name), [])
        // Crash-log availability is claimed only after listing succeeds.
        XCTAssertEqual(grant.crashLogPaths, [AppCrashLogLocation.directoryPath])
        XCTAssertNotNil(grant.appDataLease)
        XCTAssertNotNil(grant.crashLogLease)

        let leases = await access.leases
        XCTAssertEqual(leases.count, 4)
        for lease in leases {
            _ = try await lease.list()
        }

        await provider.releaseAppRoots(grant)
        for lease in leases {
            do {
                _ = try await lease.list()
                XCTFail("Root leases must close on release")
            } catch {
                XCTAssertEqual(error as? SystemAccessError, .closed)
            }
        }
    }

    /// Med2: App Data answers -2 (daemon not answering): App
    /// Groups and CrashReporter are not acquired this round.
    @MainActor
    func testTransientAppDataFailureStopsRemainingRoots() async throws {
        let roots = AppContainerRoots(deviceID: "test-device")
        let busy = SystemAccessError.acquisitionFailed(
            route: .hotd0g, code: -2, reason: "did not answer")
        let (provider, access, _) = try makeProvider(
            failuresByPath: [roots.applicationDataRoot: busy])
        do {
            _ = try await provider.acquireAppRoots()
            XCTFail("no granted root must throw")
        } catch AppRootAccessError.denied(let reasons) {
            // Both roots reported, App Groups with the same
            // transient reason (unverified, not hard-denied).
            XCTAssertTrue(reasons.contains(
                PrivilegedProbeArea.appData.displayName), reasons)
            XCTAssertTrue(reasons.contains(
                PrivilegedProbeArea.appGroups.displayName), reasons)
            XCTAssertTrue(reasons.contains(busy.localizedDescription), reasons)
        }
        let paths = await acquiredPaths(access)
        XCTAssertEqual(paths, [
            "/private/var/mobile/Containers",
            roots.applicationDataRoot])
        // Audit G5/A3: the held Containers parent lease is
        // closed before the denied throw, not leaked.
        for lease in await access.leases {
            do {
                _ = try await lease.list()
                XCTFail("leases must close on denied throw")
            } catch {
                XCTAssertEqual(error as? SystemAccessError, .closed)
            }
        }
    }

    /// Parent hard refusal falls back to per-root acquires
    /// (0.3.8: speculative parent must not stop the round).
    /// Parent transient failure on a cold cache stops the
    /// round instead (Gemini R2 P3-2): uncovered roots are
    /// not re-asked against a not-answering daemon, both
    /// are reported with the parent's transient reason,
    /// and the round throws denied.
    @MainActor
    func testContainersParentFailureFallsBackToRoots()
        async throws
    {
        let roots = AppContainerRoots(deviceID: "test-device")
        let (provider, access, _) = try makeProvider(
            failuresByPath: [
                "/private/var/mobile/Containers":
                    .permissionDenied
            ])
        let grant = try await provider.acquireAppRoots()
        XCTAssertEqual(grant.rootStates.map(\.granted),
                       [true, true])
        let acquired = await acquiredPaths(access)
        XCTAssertEqual(acquired, [
            "/private/var/mobile/Containers",
            roots.applicationDataRoot, roots.appGroupRoot,
            AppCrashLogLocation.directoryPath
        ])
        await provider.releaseAppRoots(grant)

        let busy = SystemAccessError.acquisitionFailed(
            route: .hotd0g, code: -2, reason: "did not answer")
        let (provider2, access2, _) = try makeProvider(
            failuresByPath: [
                "/private/var/mobile/Containers": busy
            ])
        do {
            _ = try await provider2.acquireAppRoots()
            XCTFail("cold-cache transient parent failure must stop the round")
        } catch AppRootAccessError.denied(let reasons) {
            XCTAssertTrue(reasons.contains(
                PrivilegedProbeArea.appData.displayName), reasons)
            XCTAssertTrue(reasons.contains(
                PrivilegedProbeArea.appGroups.displayName), reasons)
            XCTAssertTrue(reasons.contains(
                busy.localizedDescription), reasons)
        }
        // Neither root (nor CrashReporter) was re-asked.
        let acquired2 = await acquiredPaths(access2)
        XCTAssertEqual(acquired2, ["/private/var/mobile/Containers"])
    }

    /// Parent transient failure with warm cache: covered
    /// roots (and covered CrashReporter) still proceed
    /// with no daemon ask; the uncovered root is skipped
    /// with the transient reason (Gemini R2 P3-2).
    @MainActor
    func testContainersParentTransientFallsBackToCacheCoveredRoots()
        async throws
    {
        let roots = AppContainerRoots(deviceID: "test-device")
        let covered: Set<String> = [
            roots.applicationDataRoot,
            AppCrashLogLocation.directoryPath
        ]
        let busy = SystemAccessError.acquisitionFailed(
            route: .hotd0g, code: -2, reason: "did not answer")
        let (provider, access, _) = try makeProvider(
            failuresByPath: [
                "/private/var/mobile/Containers": busy
            ],
            grantCoverage: { path, _ in covered.contains(path) })
        let grant = try await provider.acquireAppRoots()
        XCTAssertEqual(grant.rootStates.map(\.granted),
                       [true, false])
        XCTAssertEqual(
            grant.rootStates.last?.reason, busy.localizedDescription)
        XCTAssertNotNil(grant.appDataLease)
        XCTAssertNil(grant.appGroupLease)
        // CrashReporter is cache-covered too: not skipped
        // by the transient stop, same as the covered root.
        XCTAssertEqual(grant.crashLogPaths,
                       [AppCrashLogLocation.directoryPath])
        XCTAssertNil(grant.crashLogUnavailableReason)
        let acquired = await acquiredPaths(access)
        XCTAssertEqual(acquired, [
            "/private/var/mobile/Containers",
            roots.applicationDataRoot,
            AppCrashLogLocation.directoryPath
        ])
        await provider.releaseAppRoots(grant)
    }

    /// Med2: App Data granted, App Groups answers -2: the grant
    /// stands, CrashReporter is not acquired this round.
    @MainActor
    func testTransientAppGroupFailureSkipsCrashReporter() async throws {
        let roots = AppContainerRoots(deviceID: "test-device")
        let busy = SystemAccessError.acquisitionFailed(
            route: .hotd0g, code: -2, reason: "did not answer")
        let (provider, access, _) = try makeProvider(
            failuresByPath: [roots.appGroupRoot: busy])
        let grant = try await provider.acquireAppRoots()
        XCTAssertEqual(grant.rootStates.map(\.granted), [true, false])
        XCTAssertEqual(
            grant.rootStates.last?.reason, busy.localizedDescription)
        XCTAssertNotNil(grant.appDataLease)
        XCTAssertNil(grant.appGroupLease)
        XCTAssertEqual(grant.crashLogPaths, [])
        XCTAssertEqual(
            grant.crashLogUnavailableReason, busy.localizedDescription)
        let paths = await acquiredPaths(access)
        XCTAssertEqual(paths, ["/private/var/mobile/Containers", roots.applicationDataRoot, roots.appGroupRoot])
        await provider.releaseAppRoots(grant)
    }

    /// Hard refusal (EPERM shape) continues as before: App
    /// Groups and CrashReporter are still acquired.
    @MainActor
    func testHardRefusalContinuesToRemainingRoots() async throws {
        let roots = AppContainerRoots(deviceID: "test-device")
        let (provider, access, _) = try makeProvider(
            failuresByPath: [roots.applicationDataRoot: .permissionDenied])
        let grant = try await provider.acquireAppRoots()
        XCTAssertEqual(grant.rootStates.map(\.granted), [false, true])
        XCTAssertNil(grant.appDataLease)
        XCTAssertNotNil(grant.appGroupLease)
        XCTAssertEqual(grant.crashLogPaths, [AppCrashLogLocation.directoryPath])
        let paths = await acquiredPaths(access)
        XCTAssertEqual(paths, [
            "/private/var/mobile/Containers",
            roots.applicationDataRoot, roots.appGroupRoot,
            AppCrashLogLocation.directoryPath
        ])
        await provider.releaseAppRoots(grant)
    }
}

final class GestaltEffectiveValueTests: XCTestCase {
    private func makeDocument(extra: [String: Any]) throws -> (GestaltDocument, MobileGestaltCacheLayout) {
        // 4 slots: ai at index 1 (boolean type 11, value 0), siriMode at
        // index 2 (integer slot, value 1). CacheExtra has no capability
        // keys, matching an untouched device.
        var cacheData = Data(count: 4 * 9)
        cacheData[4 * 8 + 1] = 1
        cacheData[2 * 8] = 1
        cacheData[4 * 8 + 2] = 1
        let document = try GestaltDocument(root: [
            "CacheUUID": "7F1DF278-18B7-4E5A-8425-09E8830DE9AF",
            "CacheData": cacheData,
            "CacheExtra": extra
        ])
        let layout = MobileGestaltCacheLayout(
            uuid: "7F1DF278-18B7-4E5A-8425-09E8830DE9AF",
            slotCount: 4,
            greenTeaIndex: 0,
            notGreenTeaIndex: 3,
            descriptors: [
                "A62OafQ85EJAiiqKn4agtg": GestaltQueryDescriptor(index: 1, type: 11),
                GestaltKeys.siriMode: GestaltQueryDescriptor(index: 2, type: 2)
            ]
        )
        return (document, layout)
    }

    func testEffectiveValueReadsCacheDataSlotWhenNoOverride() throws {
        let (document, layout) = try makeDocument(extra: [:])
        XCTAssertNil(try document.typedValue(for: "A62OafQ85EJAiiqKn4agtg"))
        let ai = try XCTUnwrap(document.effectiveValue(
            for: "A62OafQ85EJAiiqKn4agtg", using: layout))
        XCTAssertEqual(ai.value, .boolean(false))
        XCTAssertFalse(ai.isOverride)
        let siri = try XCTUnwrap(document.effectiveValue(
            for: GestaltKeys.siriMode, using: layout))
        XCTAssertEqual(siri.value, .integer(1))
        XCTAssertFalse(siri.isOverride)
    }

    func testOverrideWinsOverCacheDataSlot() throws {
        let (document, layout) = try makeDocument(
            extra: ["A62OafQ85EJAiiqKn4agtg": NSNumber(value: 1)])
        let ai = try XCTUnwrap(document.effectiveValue(
            for: "A62OafQ85EJAiiqKn4agtg", using: layout))
        XCTAssertEqual(ai.value, .integer(1))
        XCTAssertTrue(ai.isOverride)
    }

    func testUnknownKeyHasNoEffectiveValue() throws {
        let (document, layout) = try makeDocument(extra: [:])
        XCTAssertNil(document.effectiveValue(for: "rb2tKZxlj0Gm2tBmUQSLqQ", using: layout))
        XCTAssertNil(document.effectiveValue(for: "A62OafQ85EJAiiqKn4agtg", using: nil))
    }
}

final class TweakAcquireTargetTests: XCTestCase {
    func testPreferencePlistsAcquireParentDirectory() {
        for path in [
            "/private/var/mobile/Library/Preferences/com.apple.camera.plist",
            "/var/mobile/Library/Preferences/.GlobalPreferences.plist",
            "/private/var/mobile/Library/SpringBoard/com.apple.springboard.plist",
            "/private/var/mobile/Library/FrontBoard/applicationState.db"
        ] {
            let target = LiveSystemTweakAccessProvider.acquireTargetPath(
                for: URL(fileURLWithPath: path))
            XCTAssertEqual(target, "/private/var/mobile/Library", path)
        }
    }

    func testMobileGestaltAndOtherPathsUnchanged() {
        let gestalt = URL(fileURLWithPath: GestaltKeys.defaultDevicePath)
        XCTAssertEqual(
            LiveSystemTweakAccessProvider.acquireTargetPath(for: gestalt),
            gestalt.path)
        let other = URL(fileURLWithPath: "/private/var/mobile/Library/Passes/Cards")
        XCTAssertEqual(
            LiveSystemTweakAccessProvider.acquireTargetPath(for: other),
            other.path)
    }
}
