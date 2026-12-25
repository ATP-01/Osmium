// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation
import XCTest
@testable import Osmium

/// In-memory preference repository recording per-domain state, with
/// injectable write failure / silently-dropped writes for readback tests.
private actor AuditFixPreferenceRepository: PreferenceRepositoryProtocol {
    private(set) var storage: [PreferenceDomain: [String: PlistTypedValue]] = [:]
    var failingDomains: Set<PreferenceDomain> = []
    var droppingDomains: Set<PreferenceDomain> = []
    var snapshots: Set<PreferenceDomain> = []

    func seed(_ domain: PreferenceDomain, _ values: [String: PlistTypedValue]) {
        storage[domain] = values
    }

    func readDictionary(for domain: PreferenceDomain) async throws -> [String: PlistTypedValue] {
        storage[domain] ?? [:]
    }

    func write(
        domain: PreferenceDomain,
        mutations: [String: PreferenceMutation],
        note: String?
    ) async throws -> PreferenceDomainWriteResult {
        if failingDomains.contains(domain) {
            throw SystemTweaksError.accessDenied("Simulated \(domain.rawValue) write failure")
        }
        if !droppingDomains.contains(domain) {
            var dict = storage[domain] ?? [:]
            for (key, mutation) in mutations {
                switch mutation {
                case .set(let value): dict[key] = value
                case .remove: dict.removeValue(forKey: key)
                }
            }
            storage[domain] = dict
        }
        return PreferenceDomainWriteResult(
            domain: domain,
            receipt: nil,
            activation: ActivationReport(requirement: .respring)
        )
    }

    func applyTweaks(
        _ desiredStates: [String: Bool],
        domains: Set<PreferenceDomain>,
        environment: DeviceEnvironment
    ) async throws -> [PreferenceDomainWriteResult] { [] }

    func restoreDomain(_ domain: PreferenceDomain) async throws -> PreferenceDomainWriteResult {
        if failingDomains.contains(domain) {
            throw SystemTweaksError.accessDenied("Simulated \(domain.rawValue) restore failure")
        }
        storage[domain] = [:]
        return PreferenceDomainWriteResult(
            domain: domain,
            receipt: nil,
            activation: ActivationReport(requirement: .respring)
        )
    }

    func hasOriginalSnapshot(for domain: PreferenceDomain) async -> Bool {
        snapshots.contains(domain)
    }
}

final class PersonalizationAuditFixTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "PersonalizationAuditFix")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    private func makeServices() -> AppearanceServices {
        AppearanceServices(
            authorizer: env.authorizer,
            paths: env.paths,
            blobStore: env.blobStore,
            versionStore: env.versionStore,
            journalStore: env.journalStore,
            coordinator: env.coordinator,
            deviceID: "test-device-01",
            carPlayUsesSystemCodec: false
        )
    }

    // MARK: - 1. Liquid Glass Global primary, springboard best-effort (Facet)

    func testGlassSBKeysWriteGlobalOnlyOnIOS27Sandbox() async throws {
        let repository = AuditFixPreferenceRepository()
        // Global is primary (Facet semantics): a Global-only SB* value
        // presents as on; springboard domain is unwritable on iOS 27
        // sandbox and must not gate the toggle.
        await repository.seed(.globalPreferences, ["SBDisableFolderSpecular": .boolean(true)])
        let engine = GlassPolicyEngine(
            repository: repository,
            environment: DeviceEnvironment(osMajor: 27, iPhoneMajor: 17)
        )

        let initial = try await engine.load()
        XCTAssertEqual(initial.toggles["SBDisableFolderSpecular"], true)

        var desired = initial
        desired.toggles["SBDisableGlassDock"] = true
        desired.toggles["SBDisableSpecularEverywhere"] = true
        let results = try await engine.apply(desired, baseline: initial)
        // iOS 27 sandbox: springboard domain is not attempted at all
        // (known refusal); Global is the only verified write.
        XCTAssertEqual(Set(results.map(\.domain)), [.globalPreferences])
        let springboard = try await repository.readDictionary(for: .springboard)
        XCTAssertTrue(springboard.isEmpty)
        let global = try await repository.readDictionary(for: .globalPreferences)
        XCTAssertEqual(global["SBDisableGlassDock"]?.boolValue, true)
        XCTAssertEqual(global["SBDisableSpecularEverywhere"]?.boolValue, true)

        let loaded = try await engine.load()
        XCTAssertEqual(loaded.toggles["SBDisableGlassDock"], true)
        // Preview against the merged live state is empty, so the page-level
        // verification in AppearancePages passes only on a real write.
        let remaining = try engine.previewMutations(for: desired, baseline: loaded)
        XCTAssertTrue(remaining.springboard.isEmpty)
        XCTAssertTrue(remaining.global.isEmpty)

        _ = try await engine.resetToSystemDefaults()
        let resetSpringboard = try await repository.readDictionary(for: .springboard)
        let resetGlobal = try await repository.readDictionary(for: .globalPreferences)
        XCTAssertNil(resetSpringboard["SBDisableGlassDock"])
        XCTAssertNil(resetGlobal["SBDisableGlassDock"])
        XCTAssertNil(resetGlobal["SBDisableFolderSpecular"])
    }

    func testGlassSpringboardWriteFailureStillAppliesGlobal() async throws {
        let repository = AuditFixPreferenceRepository()
        await repository.setFailing([.springboard])
        let engine = GlassPolicyEngine(
            repository: repository,
            environment: DeviceEnvironment(osMajor: 27, iPhoneMajor: 17)
        )
        var desired = GlassPolicyState()
        desired.toggles["SBDisableGlassDock"] = true
        // iOS 27 sandbox: springboard unwritable, Global primary must
        // still land and verify instead of aborting the whole apply.
        let results = try await engine.apply(desired, baseline: GlassPolicyState())
        XCTAssertEqual(results.map(\.domain), [.globalPreferences])
        let global = try await repository.readDictionary(for: .globalPreferences)
        XCTAssertEqual(global["SBDisableGlassDock"]?.boolValue, true)
    }

    func testGlassReadbackMismatchThrowsInsteadOfVerified() async throws {
        let repository = AuditFixPreferenceRepository()
        await repository.setDropping([.globalPreferences])
        let engine = GlassPolicyEngine(
            repository: repository,
            environment: DeviceEnvironment(osMajor: 27, iPhoneMajor: 17)
        )
        var desired = GlassPolicyState()
        desired.toggles["SBDisableGlassDock"] = true
        do {
            _ = try await engine.apply(desired, baseline: GlassPolicyState())
            XCTFail("Expected readback verification failure")
        } catch let error as SystemTweaksError {
            guard case .writeVerificationFailed(let detail) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertTrue(detail.contains(".GlobalPreferences") || detail.contains("GlobalPreferences"))
            XCTAssertTrue(detail.contains("SBDisableGlassDock"))
        }
    }

    // MARK: - 2/3/11. Wallpaper repeat apply, uninstall keeps pack, name

    func testWallpaperRepeatApplyVerifiesAndRefreshesUninstallKeepsLocalPack() async throws {
        let providerDir = env.posterBoardDir
            .appendingPathComponent("Library/Application Support/PRBPosterExtensionDataStore/75/Extensions/com.apple.WallpaperKit.CollectionsPoster/descriptors", isDirectory: true)
        try FileManager.default.createDirectory(at: providerDir, withIntermediateDirectories: true)
        let prefsURL = env.posterBoardDir
            .appendingPathComponent("Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist")
        try FileManager.default.createDirectory(at: prefsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: ["unrelatedKey": "keep-me"],
            format: .binary,
            options: 0
        ).write(to: prefsURL, options: .atomic)

        let wallpaperPlist = try PropertyListSerialization.data(
            fromPropertyList: ["identifier": 123, "name": "TestPack"],
            format: .binary,
            options: 0
        )
        let zipData = try AppearanceTestEnv.makeZipArchive(entries: [
            .init(path: "descriptors/pack1/com.apple.posterkit.provider.descriptor.identifier", data: Data("123".utf8)),
            .init(path: "descriptors/pack1/Wallpaper.plist", data: wallpaperPlist)
        ])
        // Picked files arrive as "<UUID>-<original name>"; the pack name
        // must not carry that storage prefix.
        let zipURL = env.tempRoot.appendingPathComponent("\(UUID().uuidString)-My Pack.zip")
        try zipData.write(to: zipURL, options: .atomic)

        let engine = WallpaperPackageEngine(
            authorizer: env.authorizer,
            storageDirectory: env.wallpaperStorageDir,
            persistence: env.persistence
        )
        let packID = UUID()
        let imported = try await engine.importWallpaperArchive(at: zipURL, id: packID)
        XCTAssertEqual(imported.first?.name, "My Pack")
        XCTAssertEqual(WallpaperPackages.displayName(fromFileName: "Plain.zip"), "Plain")

        let receipt = try await engine.applyWallpaper(id: packID)
        XCTAssertEqual(receipt.installedRelatives.count, 1)
        let installedDir = env.posterBoardDir.appendingPathComponent(receipt.installedRelatives[0])

        // Repeat Apply really refreshes PosterBoard again.
        try PropertyListSerialization.data(
            fromPropertyList: ["unrelatedKey": "keep-me"],
            format: .binary,
            options: 0
        ).write(to: prefsURL, options: .atomic)
        let repeatReceipt = try await engine.applyWallpaper(id: packID)
        XCTAssertEqual(repeatReceipt.installedRelatives, receipt.installedRelatives)
        XCTAssertTrue(repeatReceipt.posterBoardRefreshed)
        let refreshedPrefs = try env.readPlistDictionary(at: prefsURL)
        XCTAssertEqual(refreshedPrefs["PBF_RESET_FILE_PROTECTIONS"] as? Bool, true)
        XCTAssertEqual(refreshedPrefs["unrelatedKey"] as? String, "keep-me")

        // A tampered installed descriptor makes repeat Apply throw, never
        // report the pack as applied.
        let idFile = installedDir.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier")
        let installedIDBytes = try Data(contentsOf: idFile)
        try Data("tampered".utf8).write(to: idFile, options: .atomic)
        do {
            _ = try await engine.applyWallpaper(id: packID)
            XCTFail("Expected externalModificationDetected on repeat apply")
        } catch let error as AppearanceError {
            guard case .externalModificationDetected = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
        }
        try installedIDBytes.write(to: idFile, options: .atomic)

        // Uninstall removes installed descriptors but keeps the local pack.
        let afterUninstall = try await engine.removeWallpaper(id: packID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: installedDir.path))
        let kept = try XCTUnwrap(afterUninstall.first(where: { $0.id == packID }))
        XCTAssertTrue(kept.installations.isEmpty)
        XCTAssertFalse(kept.isApplied)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: env.wallpaperStorageDir.appendingPathComponent("Wallpapers/\(packID.uuidString)/Pack.plist").path
        ))
    }

    // MARK: - 4. CarPlay non-default order is honoured on apply

    func testCarPlayRGBAOrderApplyMatchesPreviewInterpretation() async throws {
        let slotName = "CARWallpaperBlue-Dark.cpbitmap"
        let buffer = try CPBitmapTemplate.makeBuffer(width: 32, height: 32)
        try buffer.write(to: env.carPlayCacheDir.appendingPathComponent(slotName), options: .atomic)
        let photo = try AppearanceTestEnv.makeSolidPNG(width: 64, height: 64, r: 220, g: 40, b: 80)

        // System codec enabled: RGBA must still take the manual path.
        let engine = CarPlaySlotEngine(
            authorizer: env.authorizer,
            storageDirectory: env.carPlayStorageDir,
            persistence: env.persistence,
            useSystemCodec: true
        )
        _ = try await engine.apply(imageData: photo, to: .single(slotName), order: .rgba)

        let applied = try Data(contentsOf: env.carPlayCacheDir.appendingPathComponent(slotName), options: .uncached)
        let template = try CPBitmapTemplate.parse(applied)
        let image = try XCTUnwrap(template.previewImage(order: .rgba))
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = try XCTUnwrap(CGContext(
            data: &pixel,
            width: 1,
            height: 1,
            bitsPerComponent: 8,
            bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        // Red-dominant under RGBA interpretation; a BGRA system-codec write
        // would read back blue-dominant here.
        XCTAssertGreaterThan(Int(pixel[0]), 180)
        XCTAssertLessThan(Int(pixel[2]), 120)
    }

    // MARK: - 7/8. Layout baseline exposure and grouping invalidation

    @MainActor
    func testLayoutBaselineFlagAndStrategyChangeInvalidatesGrouping() async throws {
        _ = try env.writeIconState(pages: [["com.apple.camera", "com.apple.Music", "com.tencent.xin"]])
        let model = HomeLayoutModel(services: makeServices())
        await model.load()
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.hasOriginalBaseline)

        model.togglePage(0)
        model.setMode(.group)
        await model.generateGrouping()
        XCTAssertFalse(model.draft.folders.isEmpty)
        await model.preview()
        XCTAssertFalse(model.previewPages.isEmpty)

        model.setGroupStrategy(.byVendor)
        XCTAssertTrue(model.draft.folders.isEmpty)
        XCTAssertTrue(model.draft.remainingLoose.isEmpty)
        XCTAssertTrue(model.previewPages.isEmpty)

        // Folder edits clear a stale preview too.
        await model.generateGrouping()
        await model.preview()
        XCTAssertFalse(model.previewPages.isEmpty)
        model.addFolder(name: "Extra")
        XCTAssertTrue(model.previewPages.isEmpty)
    }

    // MARK: - 11. Video import copies are cleaned up

    @MainActor
    func testVideoClipCopiesRemovedOnRemoveAndDiscard() async throws {
        let services = makeServices()
        let imports = services.storageDirectory.appendingPathComponent("VideoImports", isDirectory: true)
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        let clipA = imports.appendingPathComponent("\(UUID().uuidString)-a.mov")
        let clipB = imports.appendingPathComponent("\(UUID().uuidString)-b.mov")
        try await AppearanceTestEnv.makeSampleVideo(at: clipA, frameCount: 20, fps: 10)
        try await AppearanceTestEnv.makeSampleVideo(at: clipB, frameCount: 20, fps: 10)

        let model = WallpaperVideoModel(services: services)
        await model.addClips([clipA, clipB])
        XCTAssertNil(model.failure)
        XCTAssertEqual(model.draft.clips.count, 2)

        model.removeClip(model.draft.clips[0])
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipA.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipB.path))

        model.discard()
        XCTAssertTrue(model.draft.clips.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: clipB.path))
    }
}

private extension AuditFixPreferenceRepository {
    func setFailing(_ domains: Set<PreferenceDomain>) { failingDomains = domains }
    func setDropping(_ domains: Set<PreferenceDomain>) { droppingDomains = domains }
}
