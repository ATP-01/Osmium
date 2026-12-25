// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Osmium

final class RestoreNeighbourUnchangedTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "RestoreNeighbourUnchanged")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    // MARK: - IconTheme: Batch Commit, Single Restore & Full Restore Leave Neighbours Untouched

    func testIconThemeBatchApplyAndRestoreLeavesNeighbourClipsAndAppsUnchanged() async throws {
        let pages: [[Any]] = [
            ["com.tencent.xin", "com.apple.camera", "com.apple.Music"]
        ]
        let (origIconState, origDesired) = try env.writeIconState(pages: pages, includeDesired: true)
        let iconStateURL = env.springBoardDir.appendingPathComponent("IconState.plist")
        let desiredURL = env.springBoardDir.appendingPathComponent("DesiredIconState.plist")

        // Create a pre-existing unrelated neighbor WebClip that Osmium does NOT own.
        let neighbourClipDir = env.webClipsDir.appendingPathComponent("NEIGHBOUR0001.webclip", isDirectory: true)
        try FileManager.default.createDirectory(at: neighbourClipDir, withIntermediateDirectories: true)
        let neighbourIconBytes = try AppearanceTestEnv.makeSolidPNG(width: 32, height: 32, r: 99, g: 88, b: 77)
        let neighbourIconURL = neighbourClipDir.appendingPathComponent("icon.png")
        try neighbourIconBytes.write(to: neighbourIconURL, options: .atomic)

        let iconA = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 255, g: 10, b: 10)
        let iconB = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 10, g: 255, b: 10)

        let engine = IconThemeEngine(
            authorizer: env.authorizer,
            storageDirectory: env.iconThemeStorageDir,
            persistence: env.persistence
        )

        // Batch with 2 valid icons + 1 invalid bundleID (3rd item fails -> first 2 remain committed).
        let batchReceipt = try await engine.applyBatch([
            IconThemeItem(bundleID: "com.tencent.xin", title: "WeChat", iconPNG: iconA),
            IconThemeItem(bundleID: "com.apple.camera", title: "Camera", iconPNG: iconB),
            IconThemeItem(bundleID: "invalid_bundle_without_dot", title: "Broken", iconPNG: iconA)
        ], hideOriginal: true)

        XCTAssertFalse(batchReceipt.succeededAll)
        XCTAssertEqual(batchReceipt.applied.count, 2)
        XCTAssertEqual(batchReceipt.failedItem?.bundleID, "invalid_bundle_without_dot")

        let recA = batchReceipt.applied[0].record
        let recB = batchReceipt.applied[1].record

        // Restore ONLY recA -> com.tencent.xin is restored, while recB, com.apple.Music, and NEIGHBOUR0001 stay untouched.
        try await engine.restore(recA)
        let dictAfterSingleRestore = try env.readPlistDictionary(at: iconStateURL)
        XCTAssertTrue(IconLayoutEngine.contains("com.tencent.xin", in: dictAfterSingleRestore))
        XCTAssertFalse(IconLayoutEngine.contains(recA.webclipID, in: dictAfterSingleRestore))
        XCTAssertTrue(IconLayoutEngine.contains(recB.webclipID, in: dictAfterSingleRestore))
        XCTAssertTrue(IconLayoutEngine.contains("com.apple.Music", in: dictAfterSingleRestore))
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.webClipsDir.appendingPathComponent("\(recA.webclipID).webclip").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: env.webClipsDir.appendingPathComponent("\(recB.webclipID).webclip").path))
        XCTAssertEqual(try Data(contentsOf: neighbourIconURL), neighbourIconBytes)

        // Full restore (.originalLayout) -> restores original IconState + DesiredIconState, removes recB, preserves neighbour WebClip.
        try await engine.restoreAll(mode: .originalLayout)
        XCTAssertEqual(try Data(contentsOf: iconStateURL, options: .uncached), origIconState)
        XCTAssertEqual(try Data(contentsOf: desiredURL, options: .uncached), origDesired)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.webClipsDir.appendingPathComponent("\(recB.webclipID).webclip").path))
        XCTAssertEqual(try Data(contentsOf: neighbourIconURL, options: .uncached), neighbourIconBytes)
        let remainingRecords = try await engine.loadRecords()
        XCTAssertTrue(remainingRecords.isEmpty)
    }

    // MARK: - WallpaperPackage: Apply, Delete Local Copy, External-Edit Guard & Restore Leave Neighbours Untouched

    func testWallpaperApplyAndRestoreOriginalLeavesNeighbourDescriptorAndPrefsUnchanged() async throws {
        let providerDir = env.posterBoardDir
            .appendingPathComponent("Library/Application Support/PRBPosterExtensionDataStore/75/Extensions/com.apple.WallpaperKit.CollectionsPoster/descriptors", isDirectory: true)
        let neighbourFile = providerDir.appendingPathComponent("existing-neighbour/Original.bin")
        try FileManager.default.createDirectory(at: neighbourFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let neighbourBytes = Data("untouched-existing-wallpaper-descriptor".utf8)
        try neighbourBytes.write(to: neighbourFile, options: .atomic)

        let prefsURL = env.posterBoardDir
            .appendingPathComponent("Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist")
        try FileManager.default.createDirectory(at: prefsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let origPrefsBytes = try PropertyListSerialization.data(
            fromPropertyList: ["unrelatedKey": "keep-me", "PBF_LOCALE_DID_CHANGE": true],
            format: .binary,
            options: 0
        )
        try origPrefsBytes.write(to: prefsURL, options: .atomic)

        // Build a valid compressed (Deflate) wallpaper descriptor ZIP pack.
        let wallpaperPlist = try PropertyListSerialization.data(
            fromPropertyList: ["identifier": 123, "name": "TestPack"],
            format: .binary,
            options: 0
        )
        let previewPNG = try AppearanceTestEnv.makeSolidPNG(width: 48, height: 48, r: 20, g: 180, b: 220)
        let zipData = try AppearanceTestEnv.makeZipArchive(entries: [
            .init(
                path: "descriptors/pack1/com.apple.posterkit.provider.descriptor.identifier",
                data: Data("123".utf8),
                deflate: true
            ),
            .init(
                path: "descriptors/pack1/Wallpaper.plist",
                data: wallpaperPlist,
                deflate: true
            ),
            .init(
                path: "descriptors/pack1/thumb.png",
                data: previewPNG,
                deflate: false
            )
        ])
        let zipURL = env.tempRoot.appendingPathComponent("valid-theme.zip")
        try zipData.write(to: zipURL, options: .atomic)

        let engine = WallpaperPackageEngine(
            authorizer: env.authorizer,
            storageDirectory: env.wallpaperStorageDir,
            persistence: env.persistence
        )

        // Import (idempotent on UUID) must not touch PosterBoard container yet.
        let packID = UUID()
        let imported = try await engine.importWallpaperArchive(at: zipURL, id: packID)
        XCTAssertEqual(imported.count, 1)
        XCTAssertFalse(imported[0].isApplied)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: providerDir.path), ["existing-neighbour"])
        let previewData = try await engine.wallpaperPreview(id: packID)
        XCTAssertNotNil(previewData)

        // Apply -> installs randomized descriptor and merges PBF_RESET_FILE_PROTECTIONS while keeping unrelated prefs.
        let receipt = try await engine.applyWallpaper(id: packID)
        XCTAssertEqual(receipt.installedRelatives.count, 1)
        XCTAssertEqual(try Data(contentsOf: neighbourFile), neighbourBytes)

        let mergedPrefs = try env.readPlistDictionary(at: prefsURL)
        XCTAssertEqual(mergedPrefs["unrelatedKey"] as? String, "keep-me")
        XCTAssertEqual(mergedPrefs["PBF_LOCALE_DID_CHANGE"] as? Bool, true)
        XCTAssertEqual(mergedPrefs["PBF_RESET_FILE_PROTECTIONS"] as? Bool, true)

        // External modification guard: modifying installed descriptor refuses removal without deleting it.
        let installedDir = env.posterBoardDir.appendingPathComponent(receipt.installedRelatives[0])
        let idFile = installedDir.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier")
        let installedIDBytes = try Data(contentsOf: idFile)
        try Data("externally-tampered".utf8).write(to: idFile, options: .atomic)
        do {
            _ = try await engine.removeWallpaper(id: packID)
            XCTFail("Expected externalModificationDetected refusal")
        } catch let error as AppearanceError {
            guard case .externalModificationDetected = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: installedDir.path))
        // Restore expected bytes, then delete imported library copy (retaining installation ownership record).
        try installedIDBytes.write(to: idFile, options: .atomic)
        try await engine.deleteImportedWallpaper(id: packID)
        let restorableBeforeRestore = try await engine.hasRestorableWallpapers()
        XCTAssertTrue(restorableBeforeRestore)

        // Restore original wallpapers -> removes installed descriptor, restores
        // original prefs, leaves neighbour untouched. The one deliberate
        // exception to byte-exact prefs: restore refreshes PosterBoard after
        // removing the descriptor (so it drops the stale descriptor instead
        // of serving it), which re-merges PBF_RESET_FILE_PROTECTIONS into
        // the restored defaults. Every pre-existing key must survive with
        // its original value, and no other key may appear.
        _ = try await engine.restoreOriginalWallpapers()
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.path))
        XCTAssertEqual(try Data(contentsOf: neighbourFile, options: .uncached), neighbourBytes)
        let restoredPrefs = try env.readPlistDictionary(at: prefsURL)
        XCTAssertEqual(restoredPrefs.count, 3)
        XCTAssertEqual(restoredPrefs["unrelatedKey"] as? String, "keep-me")
        XCTAssertEqual(restoredPrefs["PBF_LOCALE_DID_CHANGE"] as? Bool, true)
        XCTAssertEqual(restoredPrefs["PBF_RESET_FILE_PROTECTIONS"] as? Bool, true)
        let restorableAfterRestore = try await engine.hasRestorableWallpapers()
        XCTAssertFalse(restorableAfterRestore)
    }

    // MARK: - CarPlay: Single-Slot Restore Leaves Neighbour Slots Unchanged

    func testCarPlaySingleSlotRestoreLeavesNeighbourAppliedAndUnbackedSlotsUnchanged() async throws {
        let darkName = "CARWallpaperSky-Dark.cpbitmap"
        let lightName = "CARWallpaperSky-Light.cpbitmap"
        let unbackedName = "CARWallpaperForest-Dark.cpbitmap"

        let origDark = try CPBitmapTemplate.makeBuffer(width: 48, height: 32, fillBytePattern: (0x01, 0x02, 0x03, 0xFF))
        let origLight = try CPBitmapTemplate.makeBuffer(width: 48, height: 32, fillBytePattern: (0xF1, 0xF2, 0xF3, 0xFF))
        let origUnbacked = try CPBitmapTemplate.makeBuffer(width: 48, height: 32, fillBytePattern: (0x20, 0x90, 0x20, 0xFF))

        let darkURL = env.carPlayCacheDir.appendingPathComponent(darkName)
        let lightURL = env.carPlayCacheDir.appendingPathComponent(lightName)
        let unbackedURL = env.carPlayCacheDir.appendingPathComponent(unbackedName)
        try origDark.write(to: darkURL, options: .atomic)
        try origLight.write(to: lightURL, options: .atomic)
        try origUnbacked.write(to: unbackedURL, options: .atomic)

        let photoPNG = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 240, g: 120, b: 40)
        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: false
        )

        _ = try await engine.apply(imageData: photoPNG, to: .selected([darkName, lightName]), order: .bgra)
        let appliedLightBytes = try Data(contentsOf: lightURL, options: .uncached)
        XCTAssertNotEqual(appliedLightBytes, origLight)

        // Restore ONLY darkName -> darkName returns to original, while lightName stays applied and unbackedName stays original.
        try await engine.restore(slotFileName: darkName)
        XCTAssertEqual(try Data(contentsOf: darkURL, options: .uncached), origDark)
        XCTAssertEqual(try Data(contentsOf: lightURL, options: .uncached), appliedLightBytes)
        XCTAssertEqual(try Data(contentsOf: unbackedURL, options: .uncached), origUnbacked)
    }
}
