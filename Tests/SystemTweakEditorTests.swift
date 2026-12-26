import Foundation
import XCTest
@testable import Osmium

private struct TestTweakAccess: SystemTweakAccessProvider {
    let root: URL
    let lease = AuthorizedAccessLease.direct
    let deviceID = "test-device"
    var preferencesDirectory: URL { root }
    var springBoardDirectory: URL { root }
    var badgeDatabase: URL { root.appendingPathComponent("badges.db") }
    var gestaltFile: URL { root.appendingPathComponent("device.plist") }
}

final class SystemTweakEditorTests: XCTestCase {
    @MainActor
    func testMissingProviderBlocksReadAndApply() async {
        let paths = StoragePaths(rootDirectory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        let container = AppContainer(paths: paths, documentsRootURL: paths.rootDirectory)
        XCTAssertNil(container.systemTweaks)
        let editor = TweakEditor(CameraPatch(), authorized: container.systemTweaks != nil)
        await editor.load { XCTFail("Unexpected read"); return CameraPatch() }
        editor.draft.set("test", enabled: true)
        XCTAssertFalse(editor.canApply)
        await editor.apply { _, _ in
            XCTFail("Unexpected write")
            throw TweakFailure.unauthorized
        }
        XCTAssertTrue(editor.dirty)
        editor.discard()
        XCTAssertFalse(editor.dirty)
    }

    @MainActor
    func testFailedVerificationKeepsChangesAndBlocksReentry() async {
        let editor = TweakEditor(StatusBarConfig(), authorized: true)
        await editor.load { StatusBarConfig() }
        editor.draft.batteryOn = true
        editor.draft.battery = 75
        XCTAssertTrue(editor.canApply)
        XCTAssertFalse(editor.baseline.batteryOn)
        await editor.apply { _, _ in
            XCTAssertTrue(editor.busy)
            XCTAssertFalse(editor.canApply)
            await editor.apply { _, _ in
                XCTFail("Duplicate submission")
                throw TweakFailure.noChange
            }
            throw TweakFailure.mismatch
        }
        XCTAssertEqual(editor.failure, TweakFailure.mismatch.localizedDescription)
        XCTAssertNil(editor.message)
        XCTAssertEqual(editor.draft.battery, 75)
        XCTAssertTrue(editor.canApply)
        editor.discard()
        XCTAssertEqual(editor.draft, StatusBarConfig())
        XCTAssertNil(editor.failure)
        XCTAssertFalse(editor.canApply)
    }

    @MainActor
    func testCameraDraftFailureRetryAndVerifiedApply() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(rootDirectory: root.appendingPathComponent("storage"))
        try paths.ensureDirectoriesExist()
        let access = TestTweakAccess(root: root)
        let container = AppContainer(paths: paths, documentsRootURL: root, systemAccess: access)
        let services = try XCTUnwrap(container.systemTweaks)
        let model = PreferencePageModel(services: services, camera: true)
        let key = try XCTUnwrap(model.items.first?.key)
        let url = root.appendingPathComponent(PreferenceDomain.camera.fileName)
        let editor = TweakEditor(PreferenceDraft(), authorized: true)
        await editor.load(model.load)
        XCTAssertTrue(editor.loaded)
        editor.draft.states[key] = true
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertTrue(editor.canApply)

        try Data("invalid plist".utf8).write(to: url)
        await editor.apply(model.commit)
        XCTAssertNotNil(editor.failure)
        XCTAssertNil(editor.message)
        XCTAssertEqual(editor.draft.states[key], true)
        XCTAssertTrue(editor.canApply)

        try FileManager.default.removeItem(at: url)
        await editor.apply(model.commit)
        XCTAssertNil(editor.failure)
        XCTAssertFalse(editor.dirty)
        let relaunch = tweakString("tweaks.activation.relaunch", tweakString("tweaks.camera"))
        XCTAssertEqual(editor.message, tweakString("tweaks.changes_written_and_verified") + "\n" + relaunch)
        let live = try await services.camera.load()
        XCTAssertEqual(live.states[key], true)
        XCTAssertTrue(live.hasBackup)
        let versions = try await container.versionStore.allVersions()
        XCTAssertFalse(versions.isEmpty)
        editor.draft.restore = true
        await editor.apply(model.commit)
        XCTAssertNil(editor.failure)
        XCTAssertEqual(editor.baseline.states[key], false)
        XCTAssertFalse(editor.dirty)
    }

    @MainActor
    func testGestaltInspectionNeverCreatesHistory() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = StoragePaths(rootDirectory: root.appendingPathComponent("storage"))
        try paths.ensureDirectoriesExist()
        let access = TestTweakAccess(root: root)
        let container = AppContainer(paths: paths, documentsRootURL: root, systemAccess: access)
        let services = try XCTUnwrap(container.systemTweaks)
        let file = try GestaltDocument(root: ["CacheExtra": ["Test": true]]).encoded()
        try file.write(to: access.gestaltFile)
        let snapshot = try await services.gestalt.inspectDevice()
        XCTAssertEqual(snapshot.data, file)
        let backups = try await services.gestalt.backups()
        XCTAssertTrue(backups.isEmpty)
        let record = try await services.gestalt.saveManualBackup(from: snapshot)
        let saved = try await services.gestalt.backupData(for: record)
        XCTAssertEqual(saved, file)
    }

    @MainActor
    func testDefaultStorageFailurePreservesSystemAccess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let access = TestTweakAccess(root: root)
        let container = AppContainer.makeDefault(systemAccess: access) {
            throw CocoaError(.fileWriteNoPermission)
        }
        XCTAssertNotNil(container.storageFallbackWarning)
        let services = try XCTUnwrap(container.systemTweaks)
        XCTAssertEqual(services.deviceID, access.deviceID)
        let url = await services.preferences.domainURL(for: .camera)
        XCTAssertEqual(url.standardizedFileURL, root.appendingPathComponent(PreferenceDomain.camera.fileName).standardizedFileURL)
        XCTAssertNotEqual(container.paths.rootDirectory, root)
    }

    func testGestaltActivationUsesChangedCapabilitiesAndIgnoresKeep() throws {
        let island = try XCTUnwrap(CapabilityDescriptor.descriptor(id: "dynamicIsland"))
        let aod = try XCTUnwrap(CapabilityDescriptor.descriptor(id: "aod"))
        let patch = CapabilityPatch(capabilityChoices: [island.id: .enable, aod.id: .disable])
        XCTAssertEqual(GestaltActivation.pending(for: patch), .rebootRequired(forbidsRespring: false))
        XCTAssertEqual(GestaltActivation.pending(for: patch, changedKeys: Set(island.keys)), island.activation)
        XCTAssertEqual(GestaltActivation.pending(for: patch, changedKeys: Set(aod.keys)), aod.activation)
        XCTAssertEqual(GestaltActivation.pending(for: .init(dynamicIslandSubtype: .iPhone14Pro)), island.activation)
        XCTAssertEqual(GestaltActivation.pending(for: .init(capabilityChoices: [aod.id: .keep])), .immediate)
        XCTAssertEqual(GestaltActivation.pending(for: .init(modelNumberPresetID: "keep")), .immediate)
    }

    func testGestaltActivationCoversNonCapabilityChangesAndRestores() {
        let restart = ActivationRequirement.rebootRequired(forbidsRespring: false)
        let patches: [CapabilityPatch] = [
            .init(region: .codeOnly("LL")), .init(modelName: "Device"),
            .init(modelNumberPresetID: "preset"), .init(cacheOptionChoice: .enable),
            .init(wapiChoice: .restoreOriginal), .init(rawFieldOperations: ["test": .remove])
        ]
        for patch in patches {
            XCTAssertEqual(GestaltActivation.pending(for: patch), restart)
        }
        XCTAssertEqual(GestaltActivation.pending(for: .init(), restoring: true), restart)
        XCTAssertEqual(GestaltActivation.pending(for: .init(), cacheChanged: true), restart)
        XCTAssertEqual(GestaltActivation.pending(for: .init(), changedKeys: ["unknown"]), restart)
    }

    func testArchiveSelectionAndActivation() {
        let env = DeviceEnvironment(osMajor: 27, iPhoneMajor: 14)
        XCTAssertEqual(StatusOverrideFormat.defaultFor(environment: env), .keyedArchive)
        let text = verifiedMessage([.rebootRequired(forbidsRespring: true), .respring])
        XCTAssertTrue(text.contains(tweakString("tweaks.activation.restart_only")))
        XCTAssertFalse(text.contains(ActivationRequirement.respring.pendingText))
    }

    func testSpringBoardKeysCarrySpringBoardCompanion() {
        // Every SB* catalog key must write the springboard domain as a
        // companion; a Global-only SB key is invisible to SpringBoard.
        let sbItems = PreferenceCatalog.tweaks.filter { $0.key.hasPrefix("SB") }
        XCTAssertFalse(sbItems.isEmpty)
        for item in sbItems {
            XCTAssertTrue(
                item.domain == .springboard || item.companionDomains.contains(.springboard),
                "\(item.key) lacks the springboard companion domain"
            )
        }
        let clock = PreferenceCatalog.tweaks.first {
            $0.key == "SBDisableClockIconSecondsHand"
        }
        XCTAssertEqual(clock?.companionDomains, [.springboard])
    }
}
