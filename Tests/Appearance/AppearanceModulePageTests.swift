// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import UIKit
import XCTest
@testable import Osmium

private final class AppearanceCallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    /// Increments and returns the new count. Safe to call from any thread.
    @discardableResult
    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        stored += 1
        return stored
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// Page-layer tests for appearance modules. Every case runs against temporary directories and a test
/// authorizer; none of them exercises a real device location.
final class AppearanceModulePageTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "ModulePages")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    private func makeServices(
        hooks: AppearanceServiceHooks = AppearanceServiceHooks()
    ) -> AppearanceServices {
        AppearanceServices(
            authorizer: env.authorizer,
            paths: env.paths,
            blobStore: env.blobStore,
            versionStore: env.versionStore,
            journalStore: env.journalStore,
            coordinator: env.coordinator,
            deviceID: "test-device-01",
            hooks: hooks,
            carPlayUsesSystemCodec: false
        )
    }

    private func iconStateURL() -> URL {
        env.springBoardDir.appendingPathComponent("IconState.plist")
    }

    // MARK: - Authorization

    @MainActor
    func testUnauthorizedModelsFailExplicitlyAndNeverTouchDeviceOrDocuments() async throws {
        let (original, _) = try env.writeIconState(pages: [["com.apple.camera", "com.apple.Music"]])
        let iconURL = iconStateURL()

        let layout = HomeLayoutModel(services: nil)
        let icons = IconThemeModel(services: nil)
        let packs = WallpaperPackageModel(services: nil)
        let videos = WallpaperVideoModel(services: nil)
        let carPlay = CarPlayModel(services: nil)

        await layout.load()
        await icons.load()
        await packs.load()
        await videos.load()
        await carPlay.load()

        XCTAssertFalse(layout.authorized)
        XCTAssertFalse(icons.authorized)
        XCTAssertFalse(packs.authorized)
        XCTAssertFalse(videos.authorized)
        XCTAssertFalse(carPlay.authorized)

        for failure in [layout.failure, icons.failure, packs.failure, videos.failure, carPlay.failure] {
            XCTAssertEqual(failure, appearanceString("appearance.authorization.required"))
        }

        // Editing still produces a draft, but nothing can be committed without authorization.
        layout.togglePage(0)
        XCTAssertTrue(layout.dirty)
        XCTAssertFalse(layout.canApply)

        let png = try AppearanceTestEnv.makeSolidPNG(width: 32, height: 32, r: 1, g: 2, b: 3)
        icons.stage(bundleID: "com.apple.camera", title: "Camera", iconPNG: png)
        XCTAssertTrue(icons.dirty)
        XCTAssertFalse(icons.canApply)

        await layout.apply()
        await icons.apply()
        await carPlay.apply()

        // The unauthorized draft stays intact and no substitute path was written.
        XCTAssertTrue(layout.dirty)
        XCTAssertEqual(icons.draft.items.count, 1)
        XCTAssertEqual(try Data(contentsOf: iconURL), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.webClipsDir.path), [])
        let journals = try await env.journalStore.allJournals()
        let versions = try await env.versionStore.allVersions()
        XCTAssertTrue(journals.isEmpty)
        XCTAssertTrue(versions.isEmpty)
    }

    // MARK: - Draft Never Writes The Device

    @MainActor
    func testLayoutDraftAndPreviewNeverWriteDeviceVersionsOrJournals() async throws {
        let (original, originalDesired) = try env.writeIconState(
            pages: [["com.apple.weather", "com.apple.camera", "com.apple.Music"]],
            includeDesired: true
        )
        let iconURL = iconStateURL()
        let desiredURL = env.springBoardDir.appendingPathComponent("DesiredIconState.plist")

        let model = HomeLayoutModel(services: makeServices())
        await model.load()
        XCTAssertTrue(model.loaded)
        XCTAssertEqual(model.pages.count, 1)

        model.togglePage(0)
        model.setMode(.group)
        await model.generateGrouping()
        XCTAssertNil(model.conservationProblem)

        await model.preview()
        XCTAssertFalse(model.previewPages.isEmpty)
        XCTAssertTrue(model.dirty)

        XCTAssertEqual(try Data(contentsOf: iconURL), original)
        XCTAssertEqual(try Data(contentsOf: desiredURL), originalDesired)
        let journals = try await env.journalStore.allJournals()
        let versions = try await env.versionStore.allVersions()
        XCTAssertTrue(journals.isEmpty)
        XCTAssertTrue(versions.isEmpty)
    }

    @MainActor
    func testIconStagingAndCarPlayPreviewNeverWriteDevice() async throws {
        _ = try env.writeIconState(pages: [["com.apple.camera"]])
        let slotName = "CARWallpaperPreview-Dark.cpbitmap"
        let originalSlot = try CPBitmapTemplate.makeBuffer(width: 48, height: 32)
        try originalSlot.write(to: env.carPlayCacheDir.appendingPathComponent(slotName), options: .atomic)

        let services = makeServices()
        let icons = IconThemeModel(services: services)
        await icons.load()
        XCTAssertTrue(icons.loaded)

        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 200, g: 30, b: 30)
        icons.stage(bundleID: "com.apple.camera", title: "Camera", iconPNG: png)
        let unmatched = icons.stageBatch(
            fileNames: ["com.apple.camera.png", "notabundleid.png"],
            payloads: ["com.apple.camera.png": png, "notabundleid.png": png]
        )
        XCTAssertEqual(unmatched, ["notabundleid.png"])
        XCTAssertEqual(icons.draft.items.count, 1)
        XCTAssertTrue(icons.dirty)

        let carPlay = CarPlayModel(services: services)
        await carPlay.load()
        XCTAssertEqual(carPlay.slots.count, 1)
        carPlay.setImage(png, name: "photo.png")
        await carPlay.preview(slotFileName: slotName)
        XCTAssertNotNil(carPlay.previews[slotName])

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: env.webClipsDir.path), [])
        XCTAssertEqual(try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(slotName)), originalSlot)
        let journals = try await env.journalStore.allJournals()
        let versions = try await env.versionStore.allVersions()
        XCTAssertTrue(journals.isEmpty)
        XCTAssertTrue(versions.isEmpty)
    }

    // MARK: - Apply, Reread And Duplicate Submission

    @MainActor
    func testLayoutApplyRereadsDeviceAndRejectsDuplicateSubmission() async throws {
        _ = try env.writeIconState(
            pages: [["com.apple.weather", "com.apple.camera", "com.apple.Music"]],
            includeDesired: true
        )
        let iconURL = iconStateURL()
        let counter = AppearanceCallCounter()
        let services = makeServices(hooks: AppearanceServiceHooks(beforeLayoutWrite: { _ in
            counter.increment()
            return
        }))

        let model = HomeLayoutModel(services: services)
        await model.load()
        model.togglePage(0)
        model.setMode(.sortDescending)
        await model.refreshPool()
        XCTAssertTrue(model.canApply)

        // A second submission issued while the first write is in flight must be rejected.
        let submission = Task { await model.apply() }
        var waited = 0
        while counter.value == 0 && waited < 400 {
            try await Task.sleep(nanoseconds: 5_000_000)
            waited += 1
        }
        XCTAssertGreaterThan(counter.value, 0, "The device write never started.")
        await model.apply()
        await submission.value

        XCTAssertEqual(counter.value, 2, "Only one apply may reach the device (IconState + DesiredIconState).")
        XCTAssertNil(model.failure)
        XCTAssertNotNil(model.message)
        XCTAssertFalse(model.dirty)

        let onDisk = try Data(contentsOf: iconURL)
        XCTAssertEqual(model.lastVerifiedDigest, TextDiffEngine.sha256Hex(onDisk))

        let journals = try await env.journalStore.allJournals()
        XCTAssertEqual(journals.count, 1)
        XCTAssertEqual(journals.first?.phase, .completed)
        let incomplete = try await env.journalStore.incompleteJournals()
        XCTAssertTrue(incomplete.isEmpty)
    }

    @MainActor
    func testLayoutApplyFailureKeepsDraftAndLeavesDeviceUnchanged() async throws {
        let (original, _) = try env.writeIconState(pages: [["com.apple.weather", "com.apple.camera"]])
        let iconURL = iconStateURL()

        let services = makeServices(hooks: AppearanceServiceHooks(beforeLayoutWrite: { _ in
            throw AppearanceError.ioFailed("Simulated device write failure")
        }))
        let model = HomeLayoutModel(services: services)
        await model.load()
        model.togglePage(0)
        model.setMode(.sortAscending)
        await model.refreshPool()
        XCTAssertTrue(model.canApply)

        await model.apply()

        XCTAssertNotNil(model.failure)
        XCTAssertNil(model.message)
        XCTAssertTrue(model.dirty, "A failed apply must keep the user's draft for retry or discard.")
        XCTAssertTrue(model.canApply)
        XCTAssertEqual(try Data(contentsOf: iconURL), original)
        let incomplete = try await env.journalStore.incompleteJournals()
        XCTAssertTrue(incomplete.isEmpty)
    }

    // MARK: - Conservation

    @MainActor
    func testGroupingDraftConservationBlocksInvalidPlanAndValidApplyConservesIcons() async throws {
        let pages: [[Any]] = [
            ["com.apple.weather", "com.apple.camera", "com.apple.Music"],
            ["com.apple.mobilenotes", "com.apple.calculator"]
        ]
        _ = try env.writeIconState(pages: pages)
        let iconURL = iconStateURL()
        let originalDict = try env.readPlistDictionary(at: iconURL)
        let originalMultiset = IconLayoutEngine.allAppMultiset(in: originalDict)

        let services = makeServices()
        let model = HomeLayoutModel(services: services)
        await model.load()
        model.togglePage(0)
        model.togglePage(1)
        model.setMode(.group)
        await model.generateGrouping()
        XCTAssertNil(model.conservationProblem)
        XCTAssertFalse(model.draft.folders.isEmpty)

        // Dropping an app from the draft breaks icon conservation and must block the write.
        var broken = model.draft
        broken.folders[0].apps.removeLast()
        model.draft = broken
        XCTAssertNotNil(model.conservationProblem)
        XCTAssertFalse(model.canApply)

        await model.apply()
        XCTAssertNotNil(model.failure)
        XCTAssertEqual((try env.readPlistDictionary(at: iconURL)["iconLists"] as? [[Any]])?.count, 2)
        let journalsAfterBlockedApply = try await env.journalStore.allJournals()
        XCTAssertTrue(journalsAfterBlockedApply.isEmpty)

        // Regenerating a conserving plan and applying preserves the exact bundle-ID multiset.
        await model.generateGrouping()
        XCTAssertNil(model.conservationProblem)
        await model.apply()
        XCTAssertNil(model.failure)
        XCTAssertNotNil(model.message)

        let appliedDict = try env.readPlistDictionary(at: iconURL)
        XCTAssertEqual(IconLayoutEngine.allAppMultiset(in: appliedDict), originalMultiset)
        XCTAssertEqual(model.lastVerifiedDigest, TextDiffEngine.sha256Hex(try Data(contentsOf: iconURL)))
    }

    // MARK: - Icon Theme

    @MainActor
    func testIconApplyVerifiesRereadAndPartialBatchKeepsRemainder() async throws {
        _ = try env.writeIconState(pages: [["com.apple.camera", "com.apple.Music"]], includeDesired: true)
        let services = makeServices()
        let model = IconThemeModel(services: services)
        await model.load()
        XCTAssertTrue(model.loaded)

        let iconA = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 255, g: 10, b: 10)
        let iconB = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 10, g: 255, b: 10)
        model.stage(bundleID: "com.apple.camera", title: "Camera", iconPNG: iconA)
        model.stage(bundleID: "com.apple.Music", title: "Music", iconPNG: iconB)
        XCTAssertEqual(model.draft.items.count, 2)

        await model.apply()
        XCTAssertNil(model.failure)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.records.count, 2)
        XCTAssertTrue(model.draft.items.isEmpty)

        // Every committed WebClip icon is independently reread from the authorized root.
        for record in model.records {
            let digest = try await services.rereadWebClipIconDigest(webclipID: record.webclipID)
            XCTAssertFalse(digest.isEmpty)
        }

        // A batch whose second item fails on the device keeps the first commit and the remainder.
        let hookCalls = AppearanceCallCounter()
        let failingServices = makeServices(hooks: AppearanceServiceHooks(beforeIconLayoutWrite: { fileName in
            if hookCalls.increment() == 3 {
                throw AppearanceError.ioFailed("Simulated layout write failure for \(fileName)")
            }
        }))
        let failing = IconThemeModel(services: failingServices)
        await failing.load()
        failing.stage(bundleID: "com.apple.weather", title: "Weather", iconPNG: iconA)
        failing.stage(bundleID: "com.apple.calculator", title: "Calculator", iconPNG: iconB)
        XCTAssertEqual(failing.draft.items.count, 2)

        await failing.apply()

        XCTAssertNotNil(failing.partialFailure)
        XCTAssertNotNil(failing.failure)
        XCTAssertNil(failing.message)

        let committedIDs = failing.records.map(\.bundleID)
        XCTAssertTrue(committedIDs.contains("com.apple.weather"), "The first item stays committed and restorable.")
        XCTAssertFalse(committedIDs.contains("com.apple.calculator"), "The failed item must not be recorded as applied.")
        XCTAssertEqual(failing.draft.items.map(\.bundleID), ["com.apple.calculator"])
        XCTAssertTrue(failing.canApply, "The uncommitted remainder can be retried or discarded.")
        let incomplete = try await env.journalStore.incompleteJournals()
        XCTAssertTrue(incomplete.isEmpty)
    }

    @MainActor
    func testIconRereadFailureKeepsOnlyUnverifiedRemainder() async throws {
        _ = try env.writeIconState(
            pages: [["com.apple.camera", "com.apple.Music", "com.apple.weather"]],
            includeDesired: true
        )
        let counter = AppearanceCallCounter()
        let webClipsRoot = env.webClipsDir
        let services = makeServices(hooks: AppearanceServiceHooks(beforeIconLayoutWrite: { _ in
            guard counter.increment() == 5 else { return }
            for directory in try FileManager.default.contentsOfDirectory(
                at: webClipsRoot,
                includingPropertiesForKeys: nil
            ) {
                let infoURL = directory.appendingPathComponent("Info.plist")
                guard let data = try? Data(contentsOf: infoURL),
                      let raw = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
                      let info = raw as? [String: Any],
                      info["ApplicationBundleIdentifier"] as? String == "com.apple.Music"
                else { continue }
                try Data("changed after engine verification".utf8).write(
                    to: directory.appendingPathComponent("icon.png")
                )
            }
        }))
        let model = IconThemeModel(services: services)
        await model.load()
        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 20, g: 100, b: 200)
        model.stage(bundleID: "com.apple.camera", title: "Camera", iconPNG: png)
        model.stage(bundleID: "com.apple.Music", title: "Music", iconPNG: png)
        model.stage(bundleID: "com.apple.weather", title: "Weather", iconPNG: png)

        await model.apply()

        XCTAssertNotNil(model.failure)
        XCTAssertEqual(model.records.count, 3)
        XCTAssertEqual(model.draft.items.map(\.bundleID), ["com.apple.Music", "com.apple.weather"])
        XCTAssertTrue(model.canApply)
    }

    // MARK: - CarPlay

    @MainActor
    func testCarPlayPartialBatchFailureRollsBackEverySlotAndKeepsDraft() async throws {
        let slotNames = [
            "CARWallpaperBlue-Dark.cpbitmap",
            "CARWallpaperBlue-Light.cpbitmap",
            "CARWallpaperRed-Dark.cpbitmap"
        ]
        var originals: [String: Data] = [:]
        for (index, name) in slotNames.enumerated() {
            let buffer = try CPBitmapTemplate.makeBuffer(
                width: 48 + index * 16,
                height: 32,
                fillBytePattern: (UInt8(10 + index * 20), 0x30, 0x50, 0xFF)
            )
            originals[name] = buffer
            try buffer.write(to: env.carPlayCacheDir.appendingPathComponent(name), options: .atomic)
        }

        let photo = try AppearanceTestEnv.makeSolidPNG(width: 96, height: 64, r: 220, g: 40, b: 80)
        let services = makeServices(hooks: AppearanceServiceHooks(beforeCarPlaySlotWrite: { _, index in
            if index == 1 {
                throw AppearanceError.ioFailed("Simulated interruption before writing slot index 1")
            }
        }))

        let model = CarPlayModel(services: services)
        await model.load()
        XCTAssertEqual(model.slots.count, 3)
        model.setImage(photo, name: "photo.png")
        XCTAssertTrue(model.canApply)

        await model.apply()

        XCTAssertNotNil(model.failure)
        XCTAssertNil(model.message)
        XCTAssertNotNil(model.draft.imageData, "A failed apply must keep the image draft for retry.")
        XCTAssertTrue(model.canApply)

        for name in slotNames {
            let onDisk = try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(name), options: .uncached)
            XCTAssertEqual(onDisk, originals[name], "Slot \(name) was not rolled back to its original bytes.")
        }
        let incomplete = try await env.journalStore.incompleteJournals()
        XCTAssertTrue(incomplete.isEmpty)
    }

    @MainActor
    func testCarPlayRereadFailureRetriesVerificationWithoutSecondWrite() async throws {
        let slotNames = ["CARWallpaperSky-Dark.cpbitmap", "CARWallpaperSky-Light.cpbitmap"]
        for (index, name) in slotNames.enumerated() {
            let original = try CPBitmapTemplate.makeBuffer(
                width: 64,
                height: 48,
                fillBytePattern: (UInt8(20 + index * 40), 0x30, 0x50, 0xFF)
            )
            try original.write(to: env.carPlayCacheDir.appendingPathComponent(name), options: .atomic)
        }

        let writeCalls = AppearanceCallCounter()
        let rereadCalls = AppearanceCallCounter()
        let services = makeServices(hooks: AppearanceServiceHooks(
            beforeCarPlaySlotWrite: { _, _ in writeCalls.increment() },
            beforeCarPlayReread: { _ in
                if rereadCalls.increment() == 1 {
                    throw AppearanceError.ioFailed("Simulated transient slot reread failure")
                }
            }
        ))
        let model = CarPlayModel(services: services)
        await model.load()
        let photo = try AppearanceTestEnv.makeSolidPNG(width: 96, height: 64, r: 30, g: 140, b: 250)
        model.setImage(photo, name: "photo.png")

        await model.apply()

        XCTAssertNotNil(model.failure)
        XCTAssertNotNil(model.draft.imageData)
        XCTAssertEqual(writeCalls.value, 2)
        XCTAssertEqual(rereadCalls.value, 1)
        let committedJournals = try await env.journalStore.allJournals()

        await model.apply()

        XCTAssertNil(model.failure)
        XCTAssertNotNil(model.message)
        XCTAssertNil(model.draft.imageData)
        XCTAssertEqual(writeCalls.value, 2, "A transient reread failure must not rewrite the committed atomic batch.")
        XCTAssertEqual(rereadCalls.value, 3)
        let retriedJournals = try await env.journalStore.allJournals()
        XCTAssertEqual(retriedJournals.count, committedJournals.count)
    }

    @MainActor
    func testCarPlaySingleSlotApplyRereadsAndVerifiesSlot() async throws {
        let darkName = "CARWallpaperSky-Dark.cpbitmap"
        let lightName = "CARWallpaperSky-Light.cpbitmap"
        let originalDark = try CPBitmapTemplate.makeBuffer(width: 64, height: 48, fillBytePattern: (0x05, 0x05, 0x05, 0xFF))
        let originalLight = try CPBitmapTemplate.makeBuffer(width: 64, height: 48, fillBytePattern: (0xF0, 0xF0, 0xF0, 0xFF))
        try originalDark.write(to: env.carPlayCacheDir.appendingPathComponent(darkName), options: .atomic)
        try originalLight.write(to: env.carPlayCacheDir.appendingPathComponent(lightName), options: .atomic)

        let photo = try AppearanceTestEnv.makeSolidPNG(width: 128, height: 96, r: 30, g: 140, b: 250)
        let services = makeServices()
        let model = CarPlayModel(services: services)
        await model.load()
        model.setImage(photo, name: "photo.png")
        model.draft.scope = .single
        model.draft.singleSlotFileName = darkName
        XCTAssertTrue(model.canApply)

        await model.apply()

        XCTAssertNil(model.failure)
        XCTAssertNotNil(model.message)
        XCTAssertEqual(model.lastApplied.count, 1)
        XCTAssertEqual(model.lastApplied.first?.fileName, darkName)

        let writtenDark = try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(darkName), options: .uncached)
        XCTAssertNotEqual(writtenDark, originalDark)
        XCTAssertEqual(model.lastApplied.first?.verifiedSHA256, TextDiffEngine.sha256Hex(writtenDark))
        XCTAssertEqual(
            try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(lightName), options: .uncached),
            originalLight
        )
        XCTAssertNil(model.draft.imageData)
    }

    /// 0.3.3: 相册 and 文件 imports land through the same validation.
    @MainActor
    func testIconImportDataPathSharedValidation() throws {
        let model = IconThemeModel(services: nil)
        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 10, g: 20, b: 30)
        model.importSingleImageData(name: "Photo Library Image", data: png)
        XCTAssertEqual(model.pendingImage, png)
        XCTAssertEqual(model.pendingImageName, "Photo Library Image")
        XCTAssertNil(model.importFailure)

        model.importSingleImageData(name: "empty", data: Data())
        XCTAssertNotNil(model.importFailure)
        XCTAssertEqual(model.pendingImage, png, "Failed import must not clobber the pending image")

        let oversized = Data(count: IconThemeModel.maxIconBytes + 1)
        model.importSingleImageData(name: "huge", data: oversized)
        XCTAssertNotNil(model.importFailure)
        XCTAssertEqual(model.pendingImage, png)

        // Cancellation never surfaces as an import failure and does
        // not replace the previous failure text.
        let failureBeforeCancel = model.importFailure
        model.importPhotoFailed(CancellationError())
        XCTAssertEqual(model.importFailure, failureBeforeCancel)

        // Non-PNG bytes (photo library HEIC/JPEG) are transcoded to
        // PNG before staging; the engine writes pending bytes as
        // icon.png verbatim.
        let jpeg = try XCTUnwrap(UIImage(data: png)?.jpegData(compressionQuality: 0.9))
        model.importSingleImageData(name: "Photo Library Image", data: jpeg)
        let staged = try XCTUnwrap(model.pendingImage)
        XCTAssertTrue(
            staged.starts(with: [0x89, 0x50, 0x4E, 0x47]),
            "Staged icon must be PNG bytes")
        XCTAssertNil(model.importFailure)

        // Dimension bomb: header declares huge pixels in a tiny
        // file; rejected before thumbnail decode (stage 3).
        var bomb = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        bomb.append(Data([0, 0, 0, 13]))
        bomb.append(Data("IHDR".utf8))
        bomb.append(Data([0x00, 0x01, 0x86, 0xA0, 0x00, 0x01, 0x86, 0xA0,
                          8, 6, 0, 0, 0, 0, 0, 0, 0]))
        XCTAssertNil(IconThemeModel.normalizedIconPNG(bomb))

        // Undecodable bytes fail honestly and keep the staged icon.
        model.importSingleImageData(name: "junk", data: Data("not an image".utf8))
        XCTAssertNotNil(model.importFailure)
        XCTAssertEqual(model.pendingImage, staged)

        // Batch path shares the honesty: junk named .png is
        // reported unmatched, never staged verbatim.
        let unmatched = model.stageBatch(
            fileNames: ["com.apple.camera.png"],
            payloads: ["com.apple.camera.png": Data("not an image".utf8)]
        )
        XCTAssertEqual(unmatched, ["com.apple.camera.png"])
        XCTAssertTrue(model.draft.items.isEmpty)

        // Corrupt PNG (valid header, truncated body) must not pass
        // through verbatim as a fake-success icon.png (stage 4).
        let truncated = png.prefix(png.count / 2)
        XCTAssertNil(IconThemeModel.normalizedIconPNG(Data(truncated)))
    }

    /// Stage 4: one bad file in a batch lands in unmatched; the
    /// good files stage and no total-failure popup covers them.
    @MainActor
    func testIconBatchImportPartialFailureIsUnmatchedNotTotal() async throws {
        let model = IconThemeModel(services: nil)
        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 1, g: 2, b: 3)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-batch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let good = dir.appendingPathComponent("com.apple.camera.png")
        let bad = dir.appendingPathComponent("com.apple.mobilesafari.png")
        try png.write(to: good)
        try Data(count: IconThemeModel.maxIconBytes + 1).write(to: bad)

        await model.importBatch(.success([good, bad]))

        // Stage 16 contract: partial failure still surfaces a popup
        // naming the unmatched file (good file stages regardless).
        XCTAssertNotNil(model.importFailure)
        XCTAssertTrue(model.importFailure?.contains("com.apple.mobilesafari.png") ?? false)
        XCTAssertEqual(model.unmatchedNames, ["com.apple.mobilesafari.png"])
        XCTAssertEqual(model.draft.items.map(\.bundleID), ["com.apple.camera"])
    }

    /// Stage 7: duplicate bundle IDs in one batch must not
    /// silently overwrite; repeat sync stage failure bumps the
    /// re-alert token even when the text is identical.
    @MainActor
    func testIconBatchDuplicateAndStageRealertToken() async throws {
        let model = IconThemeModel(services: nil)
        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 1, g: 2, b: 3)
        let unmatched = model.stageBatch(
            fileNames: ["com.apple.camera.png", "com.apple.camera.png"],
            payloads: ["com.apple.camera.png": png]
        )
        XCTAssertEqual(unmatched, ["com.apple.camera.png"])
        XCTAssertEqual(model.draft.items.count, 1)

        // Stage 8: the duplicate guard must span the streamed
        // production batch, not reset per file. Same-named files
        // from different folders: first wins, second unmatched.
        let dirA = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-dup-a-\(UUID().uuidString)", isDirectory: true)
        let dirB = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-dup-b-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dirA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: dirB, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: dirA)
            try? FileManager.default.removeItem(at: dirB)
        }
        let first = dirA.appendingPathComponent("com.apple.mobilesafari.png")
        let second = dirB.appendingPathComponent("com.apple.mobilesafari.png")
        let otherPNG = try AppearanceTestEnv.makeSolidPNG(
            width: 64, height: 64, r: 200, g: 30, b: 30)
        try png.write(to: first)
        try otherPNG.write(to: second)
        await model.importBatch(.success([first, second]))
        XCTAssertEqual(model.unmatchedNames, ["com.apple.mobilesafari.png"])
        XCTAssertEqual(
            model.draft.items.first { $0.bundleID == "com.apple.mobilesafari" }?.iconPNG,
            IconThemeModel.normalizedIconPNG(png))

        model.stage(bundleID: "foo", title: "X", iconPNG: png)
        let firstFailure = model.failure
        let firstToken = model.failureToken
        XCTAssertNotNil(firstFailure)
        model.stage(bundleID: "foo", title: "X", iconPNG: png)
        XCTAssertEqual(model.failure, firstFailure)
        XCTAssertGreaterThan(model.failureToken, firstToken)
    }
    /// Stage 9: staged (transcoded) bytes count toward the batch
    /// cap, not just input bytes.
    @MainActor
    func testIconBatchStagedBytesCap() throws {
        let model = IconThemeModel(services: nil)
        let png = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 9, g: 9, b: 9)
        var stagedIDs: Set<String> = []
        var stagedBytes = 0
        let first = model.stageBatch(
            fileNames: ["com.apple.camera.png"],
            payloads: ["com.apple.camera.png": png],
            stagedIDs: &stagedIDs, stagedBytes: &stagedBytes,
            byteLimit: stagedBytes + 1)
        XCTAssertEqual(first, ["com.apple.camera.png"])
        XCTAssertTrue(model.draft.items.isEmpty)
        XCTAssertEqual(stagedBytes, 0)
        XCTAssertTrue(stagedIDs.isEmpty, "ID not claimed when byte cap rejects")
    }
}
