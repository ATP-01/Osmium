// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Osmium

final class ConfigMigrationTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumConfigMigrationTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - MissingVsFalse (Upstream Config Preservation + Round-Trip Export)

    func testMissingVsFalse() async throws {
        let engine = ConfigMigrationEngine(
            rootDirectory: tempRoot.appendingPathComponent("missing-vs-false", isDirectory: true)
        )

        // 1. Facet v1 payload:
        //    - Explicit `false` on `UseContinuity` & `SBShowRSSI`
        //    - Explicit `true` on `MetalForceHudEnabled`
        //    - Omitted (missing) `SBDisableParallax`
        //    - Unknown preference key with integer & nested object types
        //    - Sensitive key `pairingToken` (must be stripped & reported)
        //    - `breadcrumbOn: true` (must be forced false by Facet validation)
        let facetPayload = Data("""
        {
          "version": 1,
          "status": {
            "carrierOn": true,
            "carrier": "Osmium",
            "batteryOn": false,
            "battery": 88,
            "breadcrumbOn": true,
            "breadcrumb": "Back",
            "hideVPN": true,
            "customStatusTag": "alpha"
          },
          "presets": [
            {
              "name": "Clean Bar",
              "config": {
                "timeOn": true,
                "time": "09:41",
                "battery": 100
              }
            }
          ],
          "preferences": {
            "UseContinuity": false,
            "SBShowRSSI": false,
            "MetalForceHudEnabled": true,
            "customNumericFlag": 0,
            "customFloat": 2.5,
            "customNested": { "mode": "pro", "items": [1, 2] },
            "pairingToken": "secret-should-not-import"
          },
          "unknownTopFacetField": "preserve-me"
        }
        """.utf8)

        let facetPreview = try await engine.previewImport(
            data: facetPayload,
            sourceHint: nil,
            options: ConfigImportOptions(supportsStatusBarArchive: false)
        )
        XCTAssertTrue(facetPreview.canApply)
        XCTAssertEqual(facetPreview.sourceTool, .facet)
        XCTAssertTrue(facetPreview.explicitFalseKeys.contains("UseContinuity"))
        XCTAssertTrue(facetPreview.explicitFalseKeys.contains("SBShowRSSI"))
        XCTAssertTrue(facetPreview.missingKnownKeys.contains("SBDisableParallax"))
        XCTAssertFalse(facetPreview.missingKnownKeys.contains("UseContinuity"))
        XCTAssertTrue(facetPreview.excludedSensitiveKeys.contains("pairingToken"))
        XCTAssertEqual(facetPreview.unknownFields["unknownTopFacetField"], .string("preserve-me"))

        let facetReceipt = try await engine.migrate(
            data: facetPayload,
            sourceHint: nil,
            migrationID: "mig-facet-1",
            options: ConfigImportOptions(supportsStatusBarArchive: false)
        )
        XCTAssertEqual(facetReceipt.status, .applied)
        XCTAssertEqual(facetReceipt.excludedSensitiveKeys, ["pairingToken"])

        // 2. WQ Files v1 payload:
        //    - `WQColoredCardsOff`: explicit `false`
        //    - `WQReopenLastFolderOff`: omitted (missing -> distinct from explicit false!)
        //    - `WQHomeLayout`: integer 1 (Flow)
        //    - `WQCardColor`: array of doubles
        //    - Unknown key `WQExperimentalFlag`: null
        let wqPayload = Data("""
        {
          "source": "wq_files",
          "schemaVersion": 1,
          "preferences": {
            "WQTheme": "midnight",
            "WQColoredCardsOff": false,
            "WQHomeLayout": 1,
            "WQCardColor": [0.25, 0.5, 0.75],
            "WQExperimentalFlag": null,
            "WQFutureKnob": "keep-verbatim"
          }
        }
        """.utf8)
        _ = try await engine.migrate(data: wqPayload, migrationID: "mig-wq-1")

        // 3. GestaltX v1 payload
        let gestaltPayload = Data("""
        {
          "sourceTool": "gestaltx",
          "schemaVersion": 1,
          "preferences": {
            "GestaltX.autoReadOnLaunch": false,
            "GestaltX.preferredBackend": "hotd0g",
            "GestaltX.unknownCounter": 7
          }
        }
        """.utf8)
        _ = try await engine.migrate(data: gestaltPayload, migrationID: "mig-gx-1")

        // 4. Regitela v1 payload
        let regitelaPayload = Data("""
        {
          "source": "regitela",
          "schemaVersion": 1,
          "preferences": {
            "RegionTarget": "LL",
            "ChargeLimitAdded": false
          }
        }
        """.utf8)
        _ = try await engine.migrate(data: regitelaPayload, migrationID: "mig-reg-1")

        // 5. FilzaWorse v1 payload
        let filzaPayload = Data("""
        {
          "source": "filza_worse",
          "schemaVersion": 1,
          "preferences": {
            "FilzaShowHiddenFiles": false,
            "FilzaSortKey": 0,
            "FilzaCustomPlugin": { "enabled": true }
          }
        }
        """.utf8)
        _ = try await engine.migrate(data: filzaPayload, migrationID: "mig-fw-1")

        // Verify in-store state across all five upstream tools
        let snapshot = try await engine.currentSnapshot()
        XCTAssertEqual(Set(snapshot.toolConfigs.keys), [.facet, .wqFiles, .gestaltX, .regitela, .filzaWorse])

        // Facet validation rules: breadcrumbOn forced false; archive == false forces hideVPN false
        XCTAssertEqual(snapshot.statusBar.carrierOn, true)
        XCTAssertEqual(snapshot.statusBar.carrier, "Osmium")
        XCTAssertEqual(snapshot.statusBar.breadcrumbOn, false)
        XCTAssertEqual(snapshot.statusBar.hideVPN, false)
        XCTAssertEqual(snapshot.statusBarPresence["batteryOn"], .present)
        XCTAssertEqual(snapshot.statusBarPresence["wifiOn"], .missing)

        // Check Missing vs Explicit False & Type Preservation
        let facetRecord = try XCTUnwrap(snapshot.toolConfigs[.facet])
        XCTAssertEqual(facetRecord.sourceTool, .facet)
        XCTAssertEqual(facetRecord.presence(of: "UseContinuity"), .present)
        XCTAssertEqual(facetRecord.entries["UseContinuity"]?.valueType, .bool)
        XCTAssertEqual(facetRecord.entries["UseContinuity"]?.value, .bool(false))
        XCTAssertEqual(facetRecord.presence(of: "SBDisableParallax"), .missing)
        XCTAssertTrue(facetRecord.missingKnownKeys.contains("SBDisableParallax"))
        XCTAssertNil(facetRecord.entries["SBDisableParallax"])
        XCTAssertNil(facetRecord.entries["pairingToken"])
        // Numeric 0 stays `.integer(0)`, NEVER coerced to `.bool(false)`
        XCTAssertEqual(facetRecord.entries["customNumericFlag"]?.valueType, .integer)
        XCTAssertEqual(facetRecord.entries["customNumericFlag"]?.value, .integer(0))
        XCTAssertEqual(facetRecord.entries["customFloat"]?.valueType, .double)
        XCTAssertEqual(facetRecord.unknownFields["customNested"], .object(["mode": .string("pro"), "items": .array([.integer(1), .integer(2)])]))
        XCTAssertEqual(snapshot.unknownTopLevelFields["unknownTopFacetField"], .string("preserve-me"))

        let wqRecord = try XCTUnwrap(snapshot.toolConfigs[.wqFiles])
        XCTAssertEqual(wqRecord.presence(of: "WQColoredCardsOff"), .present)
        XCTAssertEqual(wqRecord.entries["WQColoredCardsOff"]?.value, .bool(false))
        XCTAssertEqual(wqRecord.presence(of: "WQReopenLastFolderOff"), .missing)
        XCTAssertTrue(wqRecord.missingKnownKeys.contains("WQReopenLastFolderOff"))
        XCTAssertEqual(wqRecord.entries["WQExperimentalFlag"]?.valueType, .null)
        XCTAssertEqual(wqRecord.unknownFields["WQFutureKnob"], .string("keep-verbatim"))

        let gxRecord = try XCTUnwrap(snapshot.toolConfigs[.gestaltX])
        XCTAssertEqual(gxRecord.entries["GestaltX.autoReadOnLaunch"]?.value, .bool(false))
        XCTAssertEqual(gxRecord.presence(of: "GestaltX.showAdvancedKeys"), .missing)

        let regRecord = try XCTUnwrap(snapshot.toolConfigs[.regitela])
        XCTAssertEqual(regRecord.entries["ChargeLimitAdded"]?.value, .bool(false))
        XCTAssertEqual(regRecord.presence(of: "AlwaysOnAdded"), .missing)

        let fwRecord = try XCTUnwrap(snapshot.toolConfigs[.filzaWorse])
        XCTAssertEqual(fwRecord.entries["FilzaShowHiddenFiles"]?.value, .bool(false))
        XCTAssertEqual(fwRecord.entries["FilzaSortKey"]?.valueType, .integer)
        XCTAssertEqual(fwRecord.presence(of: "FilzaDarkTheme"), .missing)

        // Export real Osmium v1 bundle and re-import into a brand-new engine
        let osmiumExport = try await engine.exportConfig(format: .osmiumBundleV1)
        XCTAssertEqual(osmiumExport.schemaVersion, 1)
        XCTAssertEqual(osmiumExport.sha256, ConfigBundleCodec.sha256Hex(osmiumExport.data))

        let cleanEngine = ConfigMigrationEngine(
            rootDirectory: tempRoot.appendingPathComponent("reimport-osmium", isDirectory: true)
        )
        let reimportReceipt = try await cleanEngine.migrate(data: osmiumExport.data, migrationID: "mig-reimport-1")
        XCTAssertEqual(reimportReceipt.status, .applied)

        let reimported = try await cleanEngine.currentSnapshot()
        XCTAssertEqual(reimported.statusBar, snapshot.statusBar)
        XCTAssertEqual(reimported.statusPresets, snapshot.statusPresets)
        XCTAssertEqual(reimported.unknownTopLevelFields, snapshot.unknownTopLevelFields)
        XCTAssertEqual(reimported.toolConfigs[.wqFiles]?.presence(of: "WQColoredCardsOff"), .present)
        XCTAssertEqual(reimported.toolConfigs[.wqFiles]?.presence(of: "WQReopenLastFolderOff"), .missing)
        XCTAssertEqual(reimported.toolConfigs[.facet]?.entries["customNumericFlag"]?.valueType, .integer)
        XCTAssertEqual(reimported.toolConfigs[.facet]?.entries["UseContinuity"]?.value, .bool(false))
        XCTAssertEqual(reimported.toolConfigs[.facet]?.presence(of: "SBDisableParallax"), .missing)

        // Also export Facet wire-compatible v1 JSON and verify it re-imports cleanly
        let facetExport = try await engine.exportConfig(format: .facetPortableV1)
        let facetCleanEngine = ConfigMigrationEngine(
            rootDirectory: tempRoot.appendingPathComponent("reimport-facet", isDirectory: true)
        )
        _ = try await facetCleanEngine.migrate(data: facetExport.data, sourceHint: .facet)
        let facetOnlyState = try await facetCleanEngine.currentSnapshot()
        XCTAssertEqual(facetOnlyState.toolConfigs[.facet]?.entries["UseContinuity"]?.value, .bool(false))
        XCTAssertEqual(facetOnlyState.toolConfigs[.facet]?.entries["MetalForceHudEnabled"]?.value, .bool(true))
        XCTAssertEqual(facetOnlyState.toolConfigs[.facet]?.presence(of: "SBDisableParallax"), .missing)
    }

    // MARK: - FutureVersionReadOnly

    func testFutureVersionReadOnly() async throws {
        // Case A: Pre-existing on-disk store written by a future schema version (schemaVersion = 99)
        let futureStoreDir = tempRoot.appendingPathComponent("future-store", isDirectory: true)
        try FileManager.default.createDirectory(at: futureStoreDir, withIntermediateDirectories: true)
        let futureEngine = ConfigMigrationEngine(rootDirectory: futureStoreDir)

        let futureStoreBytes = Data("""
        {
          "schemaVersion": 99,
          "futureOnlySubsystem": {
            "enabled": true,
            "generation": 42
          },
          "appliedMigrationIDs": ["future-mig-1"]
        }
        """.utf8)
        try futureStoreBytes.write(to: await futureEngine.storeFileURL, options: .atomic)
        let originalSHA = ConfigBundleCodec.sha256Hex(futureStoreBytes)

        // Inspect succeeds in read-only mode and exposes raw document
        let inspection = try await futureEngine.inspectStore()
        XCTAssertEqual(
            inspection.accessMode,
            .readOnlyFutureVersion(foundVersion: 99, maxSupportedVersion: OsmiumConfigState.currentSchemaVersion)
        )
        XCTAssertEqual(inspection.schemaVersion, 99)
        XCTAssertEqual(inspection.rawSHA256, originalSHA)
        XCTAssertNil(inspection.state)
        XCTAssertEqual(
            inspection.rawDocument?.objectValue?["futureOnlySubsystem"]?.objectValue?["generation"],
            .integer(42)
        )

        // Mutating migration is strictly blocked and leaves on-disk bytes untouched
        let validV1Payload = Data("""
        {
          "source": "regitela",
          "schemaVersion": 1,
          "preferences": { "RegionTarget": "JP" }
        }
        """.utf8)
        let previewOnFutureStore = try await futureEngine.previewImport(data: validV1Payload)
        XCTAssertFalse(previewOnFutureStore.canApply)
        XCTAssertTrue(previewOnFutureStore.accessMode.isReadOnly)

        do {
            _ = try await futureEngine.migrate(data: validV1Payload, migrationID: "should-block")
            XCTFail("Expected futureSchemaReadOnly error")
        } catch let error as ConfigMigrationError {
            XCTAssertEqual(error, .futureSchemaReadOnly(foundVersion: 99, maxSupportedVersion: 1))
        }

        let afterAttemptBytes = try Data(contentsOf: await futureEngine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterAttemptBytes, futureStoreBytes)
        XCTAssertEqual(ConfigBundleCodec.sha256Hex(afterAttemptBytes), originalSHA)

        // Case B: Existing v1 store receiving a future-version incoming bundle (Facet v2 & Osmium v7)
        let v1Engine = ConfigMigrationEngine(
            rootDirectory: tempRoot.appendingPathComponent("v1-store-future-import", isDirectory: true)
        )
        let initialReceipt = try await v1Engine.migrate(data: validV1Payload, migrationID: "initial-v1")
        let v1BeforeBytes = try Data(contentsOf: await v1Engine.storeFileURL, options: .uncached)

        let futureFacetV2 = Data("""
        {
          "version": 2,
          "status": {},
          "presets": [],
          "preferences": {},
          "nextGenFeature": "previewable"
        }
        """.utf8)
        let futureFacetPreview = try await v1Engine.previewImport(data: futureFacetV2, sourceHint: .facet)
        XCTAssertFalse(futureFacetPreview.canApply)
        XCTAssertEqual(futureFacetPreview.accessMode, .readOnlyFutureVersion(foundVersion: 2, maxSupportedVersion: 1))
        XCTAssertEqual(futureFacetPreview.unknownFields["nextGenFeature"], .string("previewable"))

        do {
            _ = try await v1Engine.migrate(data: futureFacetV2, sourceHint: .facet, migrationID: "future-facet")
            XCTFail("Expected futureSchemaReadOnly error for Facet v2")
        } catch let error as ConfigMigrationError {
            XCTAssertEqual(error, .futureSchemaReadOnly(foundVersion: 2, maxSupportedVersion: 1))
        }

        let futureOsmiumV7 = Data("""
        {
          "format": "osmium-config-bundle",
          "schemaVersion": 7,
          "futureSection": { "ok": true }
        }
        """.utf8)
        do {
            _ = try await v1Engine.migrate(data: futureOsmiumV7, migrationID: "future-osmium")
            XCTFail("Expected futureSchemaReadOnly error for Osmium v7")
        } catch let error as ConfigMigrationError {
            XCTAssertEqual(error, .futureSchemaReadOnly(foundVersion: 7, maxSupportedVersion: 1))
        }

        let v1AfterBytes = try Data(contentsOf: await v1Engine.storeFileURL, options: .uncached)
        XCTAssertEqual(v1AfterBytes, v1BeforeBytes)
        XCTAssertEqual(ConfigBundleCodec.sha256Hex(v1AfterBytes), initialReceipt.resultingStoreSHA256)
    }

    // MARK: - MigrationReentry (Idempotency, Failure Isolation, Interruption Resume)

    func testMigrationReentry() async throws {
        let engine = ConfigMigrationEngine(
            rootDirectory: tempRoot.appendingPathComponent("reentry-store", isDirectory: true)
        )

        // 1. Apply initial baseline config
        let baselinePayload = Data("""
        {
          "source": "wq_files",
          "schemaVersion": 1,
          "preferences": {
            "WQTheme": "sunset",
            "WQShowItemCounts": true
          }
        }
        """.utf8)
        let firstReceipt = try await engine.migrate(data: baselinePayload, migrationID: "mig-baseline")
        XCTAssertEqual(firstReceipt.status, .applied)
        let baselineStoreBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)

        // 2. Idempotent reentry: running the exact same migrationID again is a no-op
        let repeatReceipt = try await engine.migrate(data: baselinePayload, migrationID: "mig-baseline")
        XCTAssertEqual(repeatReceipt.status, .alreadyApplied)
        XCTAssertEqual(repeatReceipt.resultingStoreSHA256, firstReceipt.resultingStoreSHA256)
        let afterRepeatBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterRepeatBytes, baselineStoreBytes)

        // 3. Validation failure & staging/verification faults must NEVER alter the original config
        let badFacetPayload = Data("""
        {
          "version": 1,
          "status": { "battery": 150 },
          "presets": [],
          "preferences": {}
        }
        """.utf8)
        do {
            _ = try await engine.migrate(data: badFacetPayload, migrationID: "mig-bad-battery")
            XCTFail("Expected invalidField error for out-of-range battery")
        } catch let error as ConfigMigrationError {
            if case .invalidField(let path, _) = error {
                XCTAssertEqual(path, "status.battery")
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }
        let afterBadBatteryBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterBadBatteryBytes, baselineStoreBytes)

        let secondPayload = Data("""
        {
          "source": "regitela",
          "schemaVersion": 1,
          "preferences": {
            "RegionTarget": "LL",
            "TapToWakeAdded": true
          }
        }
        """.utf8)

        // Fault A: failure during staging write
        await engine.injectNextFault(.failDuringStagingWrite)
        do {
            _ = try await engine.migrate(data: secondPayload, migrationID: "mig-regitela-safe")
            XCTFail("Expected simulated staging write failure")
        } catch let error as ConfigMigrationError {
            if case .migrationFailed(let id, _) = error {
                XCTAssertEqual(id, "mig-regitela-safe")
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }
        let afterStagingFaultBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterStagingFaultBytes, baselineStoreBytes)

        // Fault B: staged file corrupted before verification
        await engine.injectNextFault(.corruptStagedFileBeforeVerify)
        do {
            _ = try await engine.migrate(data: secondPayload, migrationID: "mig-regitela-safe")
            XCTFail("Expected verificationFailed on corrupted staged file")
        } catch let error as ConfigMigrationError {
            if case .verificationFailed = error {
                // Expected
            } else {
                XCTFail("Unexpected error: \(error)")
            }
        }
        let afterCorruptStagedBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterCorruptStagedBytes, baselineStoreBytes)

        // 4. Interruption before atomic commit -> journal stays inProgress, original store untouched,
        //    then re-invoking migrate with the same migrationID resumes cleanly from verified staged file!
        await engine.injectNextFault(.interruptBeforeAtomicCommit)
        do {
            _ = try await engine.migrate(data: secondPayload, migrationID: "mig-regitela-resume")
            XCTFail("Expected simulated interruption before atomic commit")
        } catch is ConfigMigrationError {
            // Expected
        }
        let afterInterruptBytes = try Data(contentsOf: await engine.storeFileURL, options: .uncached)
        XCTAssertEqual(afterInterruptBytes, baselineStoreBytes)
        let interruptedJournal = try await engine.currentJournal()
        XCTAssertEqual(interruptedJournal?.state, .inProgress)
        XCTAssertEqual(interruptedJournal?.migrationID, "mig-regitela-resume")

        // Reenter with same migrationID -> resumes & commits cleanly
        let resumedReceipt = try await engine.migrate(data: secondPayload, migrationID: "mig-regitela-resume")
        XCTAssertEqual(resumedReceipt.status, .resumedAndApplied)
        let completedJournal = try await engine.currentJournal()
        XCTAssertEqual(completedJournal?.state, .completed)

        let postResumeState = try await engine.currentSnapshot()
        XCTAssertEqual(postResumeState.toolConfigs[.wqFiles]?.entries["WQTheme"]?.value, .string("sunset"))
        XCTAssertEqual(postResumeState.toolConfigs[.regitela]?.entries["RegionTarget"]?.value, .string("LL"))
        XCTAssertEqual(postResumeState.toolConfigs[.regitela]?.entries["TapToWakeAdded"]?.value, .bool(true))
        XCTAssertEqual(
            postResumeState.appliedMigrationIDs.filter { $0 == "mig-regitela-resume" }.count,
            1
        )

        // 5. Explicit resumeInterruptedMigrationIfNeeded() path
        let thirdPayload = Data("""
        {
          "source": "gestaltx",
          "schemaVersion": 1,
          "preferences": {
            "GestaltX.preferredBackend": "splork"
          }
        }
        """.utf8)
        await engine.injectNextFault(.interruptBeforeAtomicCommit)
        do {
            _ = try await engine.migrate(data: thirdPayload, migrationID: "mig-gx-explicit-resume")
            XCTFail("Expected simulated interruption")
        } catch is ConfigMigrationError {}

        let resumedViaAPI = try await engine.resumeInterruptedMigrationIfNeeded()
        XCTAssertEqual(resumedViaAPI?.status, .resumedAndApplied)
        XCTAssertEqual(resumedViaAPI?.migrationID, "mig-gx-explicit-resume")

        // Subsequent call has nothing pending
        let nothingPending = try await engine.resumeInterruptedMigrationIfNeeded()
        XCTAssertNil(nothingPending)

        // Re-running third migration returns alreadyApplied
        let thirdRepeat = try await engine.migrate(data: thirdPayload, migrationID: "mig-gx-explicit-resume")
        XCTAssertEqual(thirdRepeat.status, .alreadyApplied)
    }
}
