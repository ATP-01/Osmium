import Foundation
import XCTest
@testable import Osmium

/// Wraps the real engine with a deterministic migration fault and a submission gate so
/// Apply / duplicate-Apply / retry / discard can be verified against real on-disk storage.
private actor FaultInjectingConfigEngine: ConfigMigrationProtocol {
    private let base: ConfigMigrationEngine
    private var failNextMigrate = false
    private var migrateCount = 0

    private var shouldPauseNextMigrate = false
    private var enteredCallback: (@Sendable () -> Void)?
    private var releaseContinuation: CheckedContinuation<Void, Never>?
    private var releasedEarly = false

    init(rootDirectory: URL) {
        self.base = ConfigMigrationEngine(rootDirectory: rootDirectory)
    }

    func failNextMigrateCall() { failNextMigrate = true }

    func counts() -> Int { migrateCount }

    func pauseNextMigrate(onEntered: @escaping @Sendable () -> Void) {
        shouldPauseNextMigrate = true
        enteredCallback = onEntered
    }

    func releasePausedMigrate() {
        if let continuation = releaseContinuation {
            releaseContinuation = nil
            continuation.resume()
        } else {
            releasedEarly = true
        }
    }

    func inspectStore() async throws -> ConfigStoreInspection {
        try await base.inspectStore()
    }

    func previewImport(
        data: Data,
        sourceHint: UpstreamToolSource?,
        options: ConfigImportOptions
    ) async throws -> ConfigImportPreview {
        try await base.previewImport(data: data, sourceHint: sourceHint, options: options)
    }

    func migrate(
        data: Data,
        sourceHint: UpstreamToolSource?,
        migrationID: String?,
        options: ConfigImportOptions
    ) async throws -> ConfigMigrationReceipt {
        if shouldPauseNextMigrate {
            shouldPauseNextMigrate = false
            let callback = enteredCallback
            enteredCallback = nil
            callback?()
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if releasedEarly {
                    releasedEarly = false
                    continuation.resume()
                } else {
                    releaseContinuation = continuation
                }
            }
        }
        if failNextMigrate {
            failNextMigrate = false
            throw ConfigMigrationError.ioFailed("Simulated migration write failure.")
        }
        migrateCount += 1
        return try await base.migrate(
            data: data,
            sourceHint: sourceHint,
            migrationID: migrationID,
            options: options
        )
    }

    func resumeInterruptedMigrationIfNeeded() async throws -> ConfigMigrationReceipt? {
        try await base.resumeInterruptedMigrationIfNeeded()
    }

    func exportConfig(
        format: ConfigExportFormat,
        options: ConfigExportOptions
    ) async throws -> ConfigExportPackage {
        try await base.exportConfig(format: format, options: options)
    }

    func currentSnapshot() async throws -> OsmiumConfigState {
        try await base.currentSnapshot()
    }

    func currentJournal() async throws -> ConfigMigrationJournalEntry? {
        try await base.currentJournal()
    }
}

final class ConfigTransferViewModelTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumConfigTransferVM-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        try super.tearDownWithError()
    }

    // MARK: - Fixtures

    private func makeEngine() -> FaultInjectingConfigEngine {
        FaultInjectingConfigEngine(
            rootDirectory: tempRoot.appendingPathComponent("store-\(UUID().uuidString)", isDirectory: true)
        )
    }

    private func fileURL(name: String, payload: Data) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try payload.write(to: url, options: .atomic)
        return url
    }

    private static func wqPayload(theme: String = "midnight", counts: Bool = true) -> Data {
        Data("""
        {
          "source": "wq_files",
          "schemaVersion": 1,
          "preferences": {
            "WQTheme": "\(theme)",
            "WQShowItemCounts": \(counts)
          }
        }
        """.utf8)
    }

    private static func facetPayload() -> Data {
        Data("""
        {
          "version": 1,
          "status": { "carrierOn": true, "carrier": "Osmium", "battery": 88 },
          "presets": [],
          "preferences": {
            "UseContinuity": false,
            "MetalForceHudEnabled": true,
            "pairingToken": "should-be-excluded"
          }
        }
        """.utf8)
    }

    // MARK: - Inspection and preview versus Apply

    @MainActor
    func testInspectStoreReportsRealStoreState() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)

        await model.refresh()
        XCTAssertNil(model.loadError)
        let emptyInspection = try XCTUnwrap(model.inspection)
        XCTAssertNil(emptyInspection.rawSHA256)
        XCTAssertEqual(emptyInspection.schemaVersion, OsmiumConfigState.currentSchemaVersion)

        // A real migration must become visible in the inspected store.
        let url = try fileURL(name: "wq.json", payload: Self.wqPayload())
        await model.prepareImport(from: url)
        XCTAssertTrue(model.canApply)
        await model.apply()

        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNotNil(model.inspection?.rawSHA256)
        let snapshot = try XCTUnwrap(model.snapshot)
        XCTAssertEqual(snapshot.toolConfigs[.wqFiles]?.entries["WQTheme"]?.value, .string("midnight"))
        XCTAssertEqual(snapshot.appliedMigrationIDs.count, 1)
    }

    @MainActor
    func testPreviewIsNotSuccessAndApplyIsRequired() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "facet.json", payload: Self.facetPayload())
        await model.prepareImport(from: url)

        // Importing and previewing must not migrate anything.
        let preview = try XCTUnwrap(model.preview)
        XCTAssertTrue(preview.canApply)
        XCTAssertEqual(preview.sourceTool, .facet)
        XCTAssertTrue(preview.excludedSensitiveKeys.contains("pairingToken"))
        XCTAssertFalse(model.didApplySuccessfully)
        XCTAssertNil(model.receipt)
        let migrateCallsBeforeApply = await engine.counts()
        XCTAssertEqual(migrateCallsBeforeApply, 0)

        let beforeApply = try await engine.currentSnapshot()
        XCTAssertTrue(beforeApply.toolConfigs.isEmpty, "Preview must not change the store")

        await model.apply()
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNil(model.applyError)
        XCTAssertNil(model.pendingImport)
        let receipt = try XCTUnwrap(model.receipt)
        XCTAssertEqual(receipt.excludedSensitiveKeys, ["pairingToken"])

        let afterApply = try await engine.currentSnapshot()
        XCTAssertEqual(afterApply.toolConfigs[.facet]?.entries["UseContinuity"]?.value, .bool(false))
        XCTAssertNil(afterApply.toolConfigs[.facet]?.entries["pairingToken"])
        XCTAssertTrue(afterApply.appliedMigrationIDs.contains(receipt.migrationID))
    }

    @MainActor
    func testDraftOptionsOnlyTakeEffectOnApply() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "facet.json", payload: Self.facetPayload())
        await model.prepareImport(from: url)
        _ = try XCTUnwrap(model.preview)

        // Restricting Facet preferences is a page-local option that changes the preview only.
        model.setRestrictFacetPreferences(true)
        model.setFacetPreferenceKey("UseContinuity", allowed: false)
        await model.refreshPreview()
        let restricted = try XCTUnwrap(model.preview)
        XCTAssertTrue(restricted.ignoredKeys.contains("UseContinuity"))
        XCTAssertFalse(model.didApplySuccessfully)
        let migrateCalls = await engine.counts()
        XCTAssertEqual(migrateCalls, 0)

        await model.apply()
        XCTAssertTrue(model.didApplySuccessfully)
        let snapshot = try await engine.currentSnapshot()
        let facet = try XCTUnwrap(snapshot.toolConfigs[.facet])
        // A disallowed key is still preserved verbatim, just not marked active/compatible.
        XCTAssertEqual(facet.entries["UseContinuity"]?.value, .bool(false))
        XCTAssertTrue(facet.entries["UseContinuity"]?.isKnown ?? false)
    }

    @MainActor
    func testDuplicateApplyIsIgnoredWhileApplying() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "wq.json", payload: Self.wqPayload())
        await model.prepareImport(from: url)
        XCTAssertTrue(model.canApply)

        let started = AsyncStream<Void>.makeStream()
        await engine.pauseNextMigrate {
            started.continuation.finish()
        }

        let submission = Task { await model.apply() }
        for await _ in started.stream {}
        XCTAssertFalse(model.canApply, "A second submission must be disabled while applying")

        await model.apply()
        await engine.releasePausedMigrate()
        await submission.value

        let calls = await engine.counts()
        XCTAssertEqual(calls, 1, "Only one migration may reach the engine")
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertFalse(model.hasModifiedDraft)
    }

    @MainActor
    func testMigrationFailureKeepsDraftForRetryAndDiscard() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "wq.json", payload: Self.wqPayload())
        await model.prepareImport(from: url)
        model.setMigrationIDDraft("mig-retry")
        await engine.failNextMigrateCall()

        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertFalse(model.didApplySuccessfully)
        XCTAssertNotNil(model.pendingImport, "A failed migration must keep the imported draft")
        XCTAssertEqual(model.migrationIDDraft, "mig-retry", "Options must be retained for retry")
        XCTAssertTrue(model.canApply, "Retry must remain possible")
        XCTAssertTrue(model.outcomes.contains { $0.isFailure })

        let untouched = try await engine.currentSnapshot()
        XCTAssertTrue(untouched.toolConfigs.isEmpty, "A failed migration must not change the store")

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didApplySuccessfully)
        XCTAssertNil(model.pendingImport)
        let snapshot = try await engine.currentSnapshot()
        XCTAssertTrue(snapshot.appliedMigrationIDs.contains("mig-retry"))

        // A later failure can be discarded without writing.
        await engine.failNextMigrateCall()
        let otherURL = try fileURL(name: "wq2.json", payload: Self.wqPayload(theme: "sunset"))
        await model.prepareImport(from: otherURL)
        await model.apply()
        XCTAssertNotNil(model.applyError)
        model.discardDraft()
        XCTAssertNil(model.pendingImport)
        XCTAssertNil(model.preview)
        XCTAssertFalse(model.canApply)
        let afterDiscard = try await engine.currentSnapshot()
        XCTAssertEqual(afterDiscard.appliedMigrationIDs.count, 1, "Discard must not write")
    }

    @MainActor
    func testMalformedImportIsReportedAndNothingIsWritten() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "broken.json", payload: Data("{ not json".utf8))
        await model.prepareImport(from: url)

        XCTAssertNil(model.preview)
        XCTAssertNotNil(model.previewError)
        XCTAssertFalse(model.canApply)
        let calls = await engine.counts()
        XCTAssertEqual(calls, 0)
        let snapshot = try await engine.currentSnapshot()
        XCTAssertTrue(snapshot.toolConfigs.isEmpty)
    }

    @MainActor
    func testFutureSchemaImportIsBlockedAndReportedHonestly() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let payload = Data("""
        {
          "version": 2,
          "status": {},
          "presets": [],
          "preferences": {},
          "nextGenFeature": "previewable"
        }
        """.utf8)
        let url = try fileURL(name: "future.json", payload: payload)
        model.setSourceHint(.facet)
        await model.prepareImport(from: url)

        let preview = try XCTUnwrap(model.preview)
        XCTAssertFalse(preview.canApply)
        XCTAssertFalse(model.canApply)
        XCTAssertFalse(model.didApplySuccessfully)

        await model.apply()
        XCTAssertNil(model.receipt, "A blocked migration must never produce a receipt")
        XCTAssertFalse(model.didApplySuccessfully)
        let snapshot = try await engine.currentSnapshot()
        XCTAssertTrue(snapshot.toolConfigs.isEmpty)
    }

    // MARK: - Interrupted recovery

    @MainActor
    func testInterruptedMigrationIsStagedThenResumedAndVerified() async throws {
        let rootDirectory = tempRoot.appendingPathComponent("resume-store", isDirectory: true)
        let realEngine = ConfigMigrationEngine(rootDirectory: rootDirectory)
        let model = ConfigTransferViewModel(engine: realEngine, journalReader: realEngine)
        await model.refresh()
        XCTAssertFalse(model.hasInterruptedMigration)

        let baseline = try await realEngine.migrate(data: Self.wqPayload(), migrationID: "mig-baseline")
        XCTAssertEqual(baseline.status, .applied)

        // Interrupt a second migration before the atomic commit.
        await realEngine.injectNextFault(.interruptBeforeAtomicCommit)
        do {
            _ = try await realEngine.migrate(
                data: Self.wqPayload(theme: "sunset"),
                migrationID: "mig-interrupted"
            )
            XCTFail("Expected an interruption before the atomic commit")
        } catch is ConfigMigrationError {
            // Expected
        }

        await model.refresh()
        XCTAssertTrue(model.hasInterruptedMigration)
        XCTAssertEqual(model.journal?.migrationID, "mig-interrupted")
        XCTAssertEqual(model.journal?.state, .inProgress)

        let storeURL = rootDirectory.appendingPathComponent("config-store.json")
        let bytesBeforeResume = try Data(contentsOf: storeURL, options: .uncached)

        // Staging a resume must not write anything.
        model.stageResumeInterrupted()
        XCTAssertTrue(model.hasModifiedDraft)
        XCTAssertTrue(model.isResumeQueued)
        XCTAssertTrue(model.canApply)
        let bytesWhileStaged = try Data(contentsOf: storeURL, options: .uncached)
        XCTAssertEqual(bytesBeforeResume, bytesWhileStaged, "Staging a resume must not write")

        await model.apply()
        XCTAssertNil(model.applyError)
        XCTAssertTrue(model.didApplySuccessfully)
        let receipt = try XCTUnwrap(model.resumeReceipt)
        XCTAssertEqual(receipt.status, .resumedAndApplied)
        XCTAssertEqual(receipt.migrationID, "mig-interrupted")
        XCTAssertFalse(model.hasModifiedDraft)

        let bytesAfterResume = try Data(contentsOf: storeURL, options: .uncached)
        XCTAssertNotEqual(bytesBeforeResume, bytesAfterResume)

        let snapshot = try await realEngine.currentSnapshot()
        XCTAssertEqual(snapshot.toolConfigs[.wqFiles]?.entries["WQTheme"]?.value, .string("sunset"))
        XCTAssertTrue(snapshot.appliedMigrationIDs.contains("mig-interrupted"))

        // A second resume has nothing pending and reports the real reason.
        model.stageResumeInterrupted()
        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertFalse(model.didApplySuccessfully)
        XCTAssertTrue(model.hasModifiedDraft, "The failed resume stays staged for retry or discard")
    }

    @MainActor
    func testResumeWithoutInterruptedMigrationReportsRealReason() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine, journalReader: nil)
        await model.refresh()

        XCTAssertFalse(model.hasInterruptedMigration)
        model.stageResumeInterrupted()
        await model.apply()
        XCTAssertNotNil(model.applyError)
        XCTAssertNil(model.resumeReceipt)
        XCTAssertFalse(model.didApplySuccessfully)
    }

    // MARK: - Export

    @MainActor
    func testExportIsVerifiedAndReimportable() async throws {
        let engine = makeEngine()
        let model = ConfigTransferViewModel(engine: engine)
        await model.refresh()

        let url = try fileURL(name: "wq.json", payload: Self.wqPayload())
        await model.prepareImport(from: url)
        await model.apply()
        XCTAssertTrue(model.didApplySuccessfully)

        await model.exportConfiguration(format: .osmiumBundleV1)
        XCTAssertNil(model.exportError)
        let share = try XCTUnwrap(model.exportShare)
        let exported = try Data(contentsOf: share.url, options: .uncached)
        XCTAssertEqual(ConfigBundleCodec.sha256Hex(exported), share.sha256)

        // The exported package must decode as a real bundle.
        let decoded = try ConfigBundleCodec.decode(exported, sourceHint: .osmium)
        XCTAssertEqual(decoded.sourceTool, .osmium)
        XCTAssertTrue(decoded.compatibleKeys.contains("WQTheme"))

        await model.exportConfiguration(format: .facetPortableV1)
        XCTAssertNil(model.exportError)
        let facetShare = try XCTUnwrap(model.exportShare)
        let facetData = try Data(contentsOf: facetShare.url, options: .uncached)
        XCTAssertEqual(ConfigBundleCodec.sha256Hex(facetData), facetShare.sha256)
        let facetDecoded = try ConfigBundleCodec.decode(facetData, sourceHint: .facet)
        XCTAssertEqual(facetDecoded.sourceTool, .facet)
    }
}
