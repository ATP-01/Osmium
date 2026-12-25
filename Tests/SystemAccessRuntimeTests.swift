import Foundation
import XCTest
@testable import Osmium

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
}
