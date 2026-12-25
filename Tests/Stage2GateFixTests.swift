// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import SQLite3
import XCTest
@testable import Osmium

/// Stage-2 pre-push gate regressions (2026-12-26): icon `ignored`,
/// PosterBoard single provider, container identity scan, Wallet
/// in-place overwrite, Badge live transaction.
final class Stage2GateFixTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("stage2-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testIconHideOriginalAddsIgnoredAndRestoreRemovesIt() {
        var layout: IconLayoutEngine.Layout = [
            "iconLists": [["com.example.app", "com.example.other"]]
        ]
        _ = IconLayoutEngine.update(
            &layout, bundle: "com.example.app", clip: "clip-1",
            wasReplaced: true, hideOriginal: true)
        XCTAssertEqual(layout["ignored"] as? [String], ["com.example.app"])

        // Showing the original again (hide=false) must un-hide it.
        _ = IconLayoutEngine.update(
            &layout, bundle: "com.example.app", clip: "clip-1",
            wasReplaced: true, hideOriginal: false)
        XCTAssertNil(layout["ignored"])

        _ = IconLayoutEngine.update(
            &layout, bundle: "com.example.app", clip: "clip-1",
            wasReplaced: true, hideOriginal: nil)
        XCTAssertNil(layout["ignored"])
    }

    func testPosterProviderPathsReturnsSingleProvider() throws {
        let root = try makeTempDir()
        for identifier in WallpaperProvider.collections.identifiers {
            let dir = root.appendingPathComponent(
                "Library/Application Support/PRBPosterExtensionDataStore/75/Extensions/\(identifier)/descriptors",
                isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let paths = try WallpaperPackages.providerPaths(in: root, provider: .collections)
        XCTAssertEqual(paths.count, 1, "double provider write can trap PosterBoard picker")
    }

    func testContainerIdentityScanReadsMetadata() throws {
        let root = try makeTempDir()
        let container = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: container, withIntermediateDirectories: true)
        let plist: [String: Any] = ["MCMMetadataIdentifier": "com.apple.PosterBoard"]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0)
        try data.write(to: container.appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist"))
        let scanned = ContainerIdentity.scan(root: root.path)
        XCTAssertEqual(scanned["com.apple.PosterBoard"]?.path, container.path)
    }

    func testWalletOverwritePreservesInode() async throws {
        let root = try makeTempDir()
        let target = root.appendingPathComponent("artwork.png")
        try Data(repeating: 1, count: 100).write(to: target)
        let before = try FileManager.default.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
        let access = LocalWalletFileAccessAdapter()
        try await access.writeRegularFileAtomically(
            data: Data(repeating: 2, count: 10), to: target, within: root, permissions: nil)
        let after = try FileManager.default.attributesOfItem(atPath: target.path)[.systemFileNumber] as? NSNumber
        XCTAssertEqual(before, after, "existing card art must be overwritten in place")
        XCTAssertEqual(try Data(contentsOf: target), Data(repeating: 2, count: 10))
    }

    func testBadgeLiveTransactionWritesAndVerifies() async throws {
        let root = try makeTempDir()
        let dbURL = root.appendingPathComponent("applicationState.db")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbURL.path, &db), SQLITE_OK)
        let schema = """
            CREATE TABLE application_identifier_tab (id INTEGER PRIMARY KEY, application_identifier TEXT UNIQUE);
            CREATE TABLE key_tab (id INTEGER PRIMARY KEY, key TEXT UNIQUE);
            CREATE TABLE kvs (application_identifier INTEGER, key INTEGER, value BLOB);
            """
        XCTAssertEqual(sqlite3_exec(db, schema, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        let context = try SystemTweaksTransactionContext.makeDefault(
            rootDirectory: root.appendingPathComponent("state", isDirectory: true))
        let repository = BadgeRepository(
            databaseURL: dbURL,
            storageDirectory: root.appendingPathComponent("badges", isDirectory: true),
            executor: AuthorizedFileTransactionExecutor(context: context, lease: .direct))
        let result = try await repository.setBadge("7", for: "com.example.app")
        XCTAssertNil(result.receipt, "live transaction has no journal receipt; readback is the verification")
        let items = try await repository.loadBadges()
        XCTAssertEqual(items.first { $0.bundleID == "com.example.app" }?.badge, "7")
        // Backup baseline captured before first mutation.
        let backup = try await repository.loadBackupSnapshot()
        XCTAssertEqual(backup?.badges, [:])
    }
}
