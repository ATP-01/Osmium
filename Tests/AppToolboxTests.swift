// SPDX-License-Identifier: GPL-3.0-only
//
// AppToolboxTests.swift
// Focused ViewModel/service tests for the Toolbox App Directory, Data & Backups and Cleaner pages.
// Every case runs the real app management engines against temporary fixture roots; no device access is faked.

import Foundation
import XCTest
@testable import Osmium

// MARK: - Fixture Access Provider

/// Fixture provider returning real `AppContainerRoots` and `AppContainerAccessProtocol` behavior
/// under a temporary directory. This is the only way the engines ever see private containers.
actor FixtureAppRootAccessProvider: AppRootAccessProvider {
    private let grant: AppAuthorizedRootGrant
    private var acquireCount = 0
    private var releaseCount = 0
    private var failNextAcquire = false

    init(roots: AppContainerRoots, crashLogPaths: [String] = []) {
        self.grant = AppAuthorizedRootGrant(
            roots: roots,
            access: DirectPosixContainerAccess(),
            crashLogPaths: crashLogPaths,
            protectedSystemPrefixes: []
        )
    }

    var acquired: Int { acquireCount }
    var released: Int { releaseCount }

    func failNext() {
        failNextAcquire = true
    }

    func acquireAppRoots() async throws -> AppAuthorizedRootGrant {
        acquireCount += 1
        if failNextAcquire {
            failNextAcquire = false
            throw AppRootAccessError.denied("fixture denied")
        }
        return grant
    }

    func releaseAppRoots(_ grant: AppAuthorizedRootGrant) async {
        releaseCount += 1
    }
}

/// Access that reports every path as denied, used to prove the engines honor the access protocol.
struct DenyingContainerAccess: AppContainerAccessProtocol {
    func ensureAccess(to path: String) -> Bool { false }
    func listContainerPaths(in rootPath: String) -> [String] { [] }
}

// MARK: - Harness

struct AppToolboxHarness {
    let root: URL
    let paths: StoragePaths
    let service: AppToolboxService
    let provider: FixtureAppRootAccessProvider?
    let applicationDataRoot: URL
    let bundleID: String
    let containerURL: URL

    init(
        name: String,
        withProvider: Bool = true,
        bundleID: String = "com.example.fixture",
        crashLogPaths: [String] = []
    ) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("OsmiumAppToolboxTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        let paths = StoragePaths(rootDirectory: root.appendingPathComponent("Support", isDirectory: true))
        try paths.ensureDirectoriesExist()

        let dataRoot = root.appendingPathComponent("Containers/Data/Application", isDirectory: true)
        try fm.createDirectory(at: dataRoot, withIntermediateDirectories: true)
        let containerURL = dataRoot.appendingPathComponent("UUID-0001", isDirectory: true)
        try fm.createDirectory(at: containerURL, withIntermediateDirectories: true)

        // Real container layout the engines expect.
        try Self.writeContainerMetadata(bundleID: bundleID, at: containerURL)
        for dir in ["Documents", "Library/Caches", "Library/Preferences", "tmp"] {
            try fm.createDirectory(
                at: containerURL.appendingPathComponent(dir, isDirectory: true),
                withIntermediateDirectories: true
            )
        }
        try Data("hello".utf8).write(to: containerURL.appendingPathComponent("Documents/keep.txt"))
        try Data("cache-bytes".utf8).write(to: containerURL.appendingPathComponent("Library/Caches/blob.bin"))
        try Data("temp-bytes".utf8).write(to: containerURL.appendingPathComponent("tmp/scratch.bin"))
        try Data("<plist/>".utf8).write(to: containerURL.appendingPathComponent("Library/Preferences/pref.plist"))

        let roots = AppContainerRoots(
            deviceID: "fixture-device",
            applicationDataRoot: dataRoot.path,
            pluginDataRoot: root.appendingPathComponent("Containers/Data/PluginKitPlugin", isDirectory: true).path,
            appGroupRoot: root.appendingPathComponent("Containers/Shared/AppGroup", isDirectory: true).path,
            bundleRoot: root.appendingPathComponent("containers/Bundle/Application", isDirectory: true).path,
            launchServicesStorePath: nil
        )

        let blobStore = JSONBlobStore(paths: paths)
        let versionStore = JSONVersionStore(paths: paths)
        let journalStore = JSONJournalStore(paths: paths)
        let taskStore = JSONTaskStore(paths: paths)
        let coordinator = TaskCoordinator(taskStore: taskStore)

        let provider: FixtureAppRootAccessProvider? = withProvider
            ? FixtureAppRootAccessProvider(roots: roots, crashLogPaths: crashLogPaths)
            : nil

        self.root = root
        self.paths = paths
        self.provider = provider
        self.applicationDataRoot = dataRoot
        self.bundleID = bundleID
        self.containerURL = containerURL
        self.service = AppToolboxService(
            paths: paths,
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: coordinator,
            rootAccessProvider: provider
        )
    }

    static func writeContainerMetadata(bundleID: String, at containerURL: URL) throws {
        let plist: [String: Any] = ["MCMMetadataIdentifier": bundleID]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist,
            format: .xml,
            options: 0
        )
        try data.write(
            to: containerURL.appendingPathComponent(AppPathSafety.containerMetadataFileName),
            options: .atomic
        )
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A native backup directory written by the real `BackupImporter`, used for restore tests.
    func makeNativeBackupDirectory() throws -> URL {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("BackupSource", isDirectory: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Documents", isDirectory: true), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("Library", isDirectory: true), withIntermediateDirectories: true)
        try Data("restored-document".utf8).write(to: dir.appendingPathComponent("Documents/restored.txt"))
        try Data("restored-library".utf8).write(to: dir.appendingPathComponent("Library/restored.bin"))

        let documentsSig = try TreeSignatureEngine.treeContentSignature(
            at: dir.appendingPathComponent("Documents").path,
            recordListing: true
        )
        let librarySig = try TreeSignatureEngine.treeContentSignature(
            at: dir.appendingPathComponent("Library").path,
            recordListing: true
        )
        let manifest = AppBackupManifest(
            format: 1,
            complete: true,
            bundleID: bundleID,
            created: Date(),
            reason: nil,
            sequence: 1,
            name: "fixture",
            kind: nil,
            parts: ["Documents", "Library"],
            partHashes: ["Documents": documentsSig.digest, "Library": librarySig.digest],
            takenWhileChanging: false
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(manifest).write(to: dir.appendingPathComponent("manifest.json"), options: .atomic)
        return dir
    }
}

// MARK: - No-Provider Behavior

final class AppToolboxNoProviderTests: XCTestCase {
    private var harness: AppToolboxHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try AppToolboxHarness(name: "NoProvider", withProvider: false)
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testServiceRefusesSessionWithoutProvider() async {
        XCTAssertFalse(harness.service.hasRootAccessProvider)
        do {
            _ = try await harness.service.makeAuthorizedSession()
            XCTFail("A session must not be produced without an authorized provider")
        } catch let error as AppRootAccessError {
            XCTAssertEqual(error, .authorizationRequired)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testDirectoryViewModelReportsAuthorizationRequired() async {
        let model = AppDirectoryViewModel(service: harness.service)
        XCTAssertTrue(model.requiresAuthorization)
        XCTAssertFalse(model.isAuthorized)

        await model.scan(measureSizes: false)

        XCTAssertNil(model.snapshot, "No container may be enumerated without authorization")
        XCTAssertNotNil(model.errorMessage)
        XCTAssertTrue(model.entries.isEmpty)
    }

    @MainActor
    func testBackupViewModelBlocksPrivateOperationsButAllowsOfflineInspect() async throws {
        let model = DataBackupViewModel(service: harness.service)
        XCTAssertTrue(model.requiresAuthorization)
        XCTAssertFalse(model.canApply)

        await model.loadInstances()
        XCTAssertTrue(model.instances.isEmpty)
        XCTAssertNotNil(model.errorMessage)

        // Offline inspection must still work without private access.
        let source = try harness.makeNativeBackupDirectory()
        await model.chooseSource(source)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.inspected.count, 1)
        XCTAssertEqual(model.inspected.first?.bundleID, harness.bundleID)

        // Staging is offline and must not touch the container.
        await model.stageCurrentImport()
        XCTAssertNotNil(model.staged)
        XCTAssertEqual(model.staged?.verifiedPartCount, 2)

        // Restore still requires real target access.
        await model.planRestore()
        XCTAssertNil(model.plan)
        XCTAssertFalse(model.canApply)
    }

    @MainActor
    func testCleanerViewModelBlocksScanAndClean() async {
        let model = CleanerViewModel(service: harness.service)
        XCTAssertTrue(model.requiresAuthorization)
        XCTAssertFalse(model.canApply)

        await model.scan()

        XCTAssertNil(model.report)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.canApply)
    }

    func testDirectPosixAccessIsNotAnAuthorizationGrant() async {
        // A plain existence probe must never stand in for an authorized provider.
        let access = DirectPosixContainerAccess()
        XCTAssertTrue(access.ensureAccess(to: harness.applicationDataRoot.path))
        do {
            _ = try await harness.service.makeAuthorizedSession()
            XCTFail("fileExists must not authorize private container access")
        } catch {
            XCTAssertTrue(error is AppRootAccessError)
        }
    }

    func testDenyingAccessYieldsNoContainers() throws {
        let resolver = InstanceResolver(
            roots: AppContainerRoots(
                deviceID: "fixture",
                applicationDataRoot: harness.applicationDataRoot.path,
                pluginDataRoot: harness.root.appendingPathComponent("nope-plugin").path,
                appGroupRoot: harness.root.appendingPathComponent("nope-group").path,
                bundleRoot: harness.root.appendingPathComponent("nope-bundle").path,
                launchServicesStorePath: nil
            ),
            access: DenyingContainerAccess()
        )
        let instances = try resolver.resolveAllInstances()
        XCTAssertTrue(instances.isEmpty, "A denying access protocol must enumerate nothing")
    }
}

// MARK: - Draft-Only & Apply

final class AppToolboxDraftAndApplyTests: XCTestCase {
    private var harness: AppToolboxHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try AppToolboxHarness(name: "DraftApply")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testDraftChangesNeverTouchDeviceBeforeApply() async throws {
        let model = DataBackupViewModel(service: harness.service)
        await model.loadInstances()
        XCTAssertNil(model.errorMessage, model.errorMessage ?? "")
        XCTAssertFalse(model.instances.isEmpty)

        let instance = try XCTUnwrap(model.instances.first)
        model.selectTarget(instance)
        model.setOperation(.createBackup)
        model.draft.note = "draft only"
        model.draft.tolerateChangingSource = true

        XCTAssertTrue(model.hasModifiedConfiguration)
        XCTAssertTrue(model.canApply)

        // Nothing was written: no backup directory may exist yet.
        let backupRoot = harness.service.backupRootURL
        let before = (try? FileManager.default.contentsOfDirectory(atPath: backupRoot.path)) ?? []
        XCTAssertTrue(before.isEmpty, "Draft edits must not create any backup on disk")

        await model.apply()

        XCTAssertNotNil(model.lastBackupReceipt)
        XCTAssertFalse(model.hasModifiedConfiguration, "Apply must clear the modified state")
        if case .verified = model.outcome {
            // expected
        } else {
            XCTFail("Expected a verified outcome after a real backup, got \(String(describing: model.outcome))")
        }
        let after = (try? FileManager.default.contentsOfDirectory(atPath: backupRoot.path)) ?? []
        XCTAssertFalse(after.isEmpty, "Apply must actually create the backup")
    }

    @MainActor
    func testDuplicateApplyIsIgnoredWhileRunning() async throws {
        let model = DataBackupViewModel(service: harness.service)
        await model.loadInstances()
        let instance = try XCTUnwrap(model.instances.first)
        model.selectTarget(instance)
        model.setOperation(.createBackup)
        model.draft.note = "duplicate"

        let provider = try XCTUnwrap(harness.provider)
        let acquiresBefore = await provider.acquired

        // Both calls are issued before either can run, so the second must be refused by the
        // running-guard rather than by ordering.
        async let first: Void = model.apply()
        async let second: Void = model.apply()
        _ = await (first, second)

        let acquiresAfter = await provider.acquired
        XCTAssertEqual(
            acquiresAfter - acquiresBefore,
            1,
            "A concurrent duplicate Apply must not start a second mutation"
        )
        XCTAssertNotNil(model.lastBackupReceipt)
    }

    @MainActor
    func testCleanerDraftSelectionDoesNotDeleteUntilApply() async {
        let model = CleanerViewModel(service: harness.service)
        await model.scan()
        XCTAssertNotNil(model.report, model.errorMessage ?? "")
        XCTAssertFalse(model.entries.isEmpty)

        let cacheFile = harness.containerURL.appendingPathComponent("Library/Caches/blob.bin")
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheFile.path))

        model.selectAllSelectable()
        XCTAssertTrue(model.canApply)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: cacheFile.path),
            "Selection is a draft and must not delete anything"
        )

        await model.apply()

        XCTAssertFalse(
            FileManager.default.fileExists(atPath: cacheFile.path),
            "Apply must actually delete the selected cache contents"
        )
        XCTAssertNotNil(model.lastCleanResult)
        // Success must come from the post-clean rescan, not from the plan.
        if case .verified = model.outcome {
            // expected
        } else {
            XCTFail("Expected a verified outcome, got \(String(describing: model.outcome))")
        }
        // Protected container metadata must survive.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL
                .appendingPathComponent(AppPathSafety.containerMetadataFileName).path
        ))
    }

    @MainActor
    func testCleanerStaleScanBlocksApply() async {
        let model = CleanerViewModel(service: harness.service)
        await model.scan()
        XCTAssertFalse(model.scanIsStale)
        model.selectAllSelectable()
        XCTAssertTrue(model.canApply)

        // Changing scan configuration invalidates the report until a rescan.
        model.draft.minimumDisplayBytes = 1_048_576
        XCTAssertTrue(model.scanIsStale)
        XCTAssertFalse(model.canApply)

        await model.apply()
        XCTAssertNil(model.lastCleanResult, "Apply must refuse to run against a stale scan")
    }

    func testIntentAppBackendCleansBacksUpAndLists() async throws {
        let backend = AppToolboxIntentBackend(service: harness.service)

        let freed = try await backend.cleanAppCaches(bundleID: harness.bundleID)
        XCTAssertGreaterThan(freed, 0)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: harness.containerURL.appendingPathComponent("Library/Caches/blob.bin").path
        ))

        let backupPath = try await backend.backupApp(bundleID: harness.bundleID)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupPath))
        let listed = try await backend.listBackups(identifier: harness.bundleID)
        XCTAssertEqual(listed, [backupPath])

        do {
            _ = try await backend.cleanAppCaches(bundleID: "com.example.missing")
            XCTFail("Unknown bundle must not report success")
        } catch let error as IntentDispatchError {
            XCTAssertEqual(error, .notFound("com.example.missing"))
        }
    }

    @MainActor
    func testCrashLogAvailabilityReflectsGrant() async throws {
        // Fixture grant has no crash-log paths: toggle must report
        // unavailable and refuse to stay on.
        let model = CleanerViewModel(service: harness.service)
        model.draft.includeCrashLogs = true
        await model.refreshCrashLogAvailability()
        guard case .unavailable = model.crashLogAvailability else {
            XCTFail("Expected unavailable, got \(model.crashLogAvailability)")
            return
        }
        XCTAssertFalse(model.draft.includeCrashLogs)

        // A grant that does cover a crash-log directory reports available
        // and a scan including it finds the crash-log entry.
        let crashDir = harness.root.appendingPathComponent("CrashReporter", isDirectory: true)
        try FileManager.default.createDirectory(at: crashDir, withIntermediateDirectories: true)
        try Data(repeating: 0x41, count: 4096).write(
            to: crashDir.appendingPathComponent("fixture.crash")
        )
        let crashHarness = try AppToolboxHarness(
            name: "CrashLogs", crashLogPaths: [crashDir.path]
        )
        defer { crashHarness.cleanup() }
        let crashModel = CleanerViewModel(service: crashHarness.service)
        await crashModel.refreshCrashLogAvailability()
        XCTAssertEqual(crashModel.crashLogAvailability, .available)
        crashModel.draft.includeCrashLogs = true
        await crashModel.scan()
        XCTAssertNil(crashModel.errorMessage, crashModel.errorMessage ?? "")
        XCTAssertTrue(
            crashModel.entries.contains { $0.kind == .crashLogs },
            "Scan with crash logs included must surface the crash-log entry"
        )
    }

    @MainActor
    func testDiscardRestoresAppliedConfiguration() async {
        let model = CleanerViewModel(service: harness.service)
        await model.scan()
        model.selectAllSelectable()
        model.draft.includeCrashLogs = true
        XCTAssertTrue(model.hasModifiedConfiguration)

        model.discardDraft()

        XCTAssertFalse(model.hasModifiedConfiguration)
        XCTAssertFalse(model.draft.includeCrashLogs)
    }
}

// MARK: - Restore: Success After Reread, Failure Retry/Discard, Partial

final class AppToolboxRestoreTests: XCTestCase {
    private var harness: AppToolboxHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try AppToolboxHarness(name: "Restore")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    @MainActor
    private func preparedModel() async throws -> DataBackupViewModel {
        let model = DataBackupViewModel(service: harness.service)
        await model.loadInstances()
        XCTAssertNil(model.errorMessage, model.errorMessage ?? "")
        let instance = try XCTUnwrap(model.instances.first)
        model.selectTarget(instance)
        model.setOperation(.restore)
        let source = try harness.makeNativeBackupDirectory()
        await model.chooseSource(source)
        XCTAssertNil(model.errorMessage, model.errorMessage ?? "")
        return model
    }

    @MainActor
    func testPlanIsPreviewOnlyAndApplyRestoresThenVerifies() async throws {
        let model = try await preparedModel()

        await model.planRestore()
        XCTAssertNotNil(model.plan)
        XCTAssertTrue(model.planIsCurrent)
        XCTAssertTrue(model.canApply)
        if case .info = model.outcome {
            // A plan must never be reported as a success.
        } else {
            XCTFail("A plan must be reported as info, got \(String(describing: model.outcome))")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: harness.containerURL.appendingPathComponent("Documents/restored.txt").path
            ),
            "Planning must not write anything"
        )

        await model.apply()

        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: harness.containerURL.appendingPathComponent("Documents/restored.txt").path
            )
        )
        let receipt = try XCTUnwrap(model.lastRestoreReceipt)
        XCTAssertTrue(receipt.isFullyVerified)
        XCTAssertTrue(receipt.rereadComplete)
        if case .verified = model.outcome {
            // expected
        } else {
            XCTFail("Expected a verified restore outcome, got \(String(describing: model.outcome))")
        }
        XCTAssertFalse(model.hasModifiedConfiguration)
        XCTAssertNil(model.plan, "A fully verified restore clears the reviewed plan")
    }

    @MainActor
    func testConfigurationChangeInvalidatesReviewedPlan() async throws {
        let model = try await preparedModel()
        await model.planRestore()
        XCTAssertTrue(model.planIsCurrent)

        model.draft.mergeSemantics = .exactRestore

        XCTAssertFalse(model.planIsCurrent, "A changed configuration must invalidate the plan")
        XCTAssertFalse(model.canApply)
    }

    @MainActor
    func testFailureRetainsDraftAndPlanForRetryOrDiscard() async throws {
        let model = try await preparedModel()
        await model.planRestore()
        XCTAssertTrue(model.canApply)

        // Real engine failure: the restore planner re-validates the target before any mutation.
        // Replacing the container directory changes its (dev, ino), which the reviewed target still
        // records, so `InstanceResolver.validateInstance` must refuse to write.
        let fm = FileManager.default
        let moved = harness.containerURL
            .deletingLastPathComponent()
            .appendingPathComponent("UUID-0001-replaced", isDirectory: true)
        try fm.moveItem(at: harness.containerURL, to: moved)
        try fm.createDirectory(at: harness.containerURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(bundleID: harness.bundleID, at: harness.containerURL)
        for dir in ["Documents", "Library/Caches", "Library/Preferences", "tmp"] {
            try fm.createDirectory(
                at: harness.containerURL.appendingPathComponent(dir, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        await model.apply()

        XCTAssertNotNil(model.errorMessage, "A real engine failure must surface its own message")
        if case .failure = model.outcome {
            // expected
        } else {
            XCTFail("Expected a failure outcome, got \(String(describing: model.outcome))")
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: harness.containerURL.appendingPathComponent("Documents/restored.txt").path
            ),
            "A failed restore must not leave the backup's content behind"
        )
        XCTAssertTrue(model.hasModifiedConfiguration, "A failure must retain the user's configuration")
        XCTAssertNotNil(model.plan, "A failure must retain the reviewed plan for retry")

        model.discardDraft()
        XCTAssertFalse(model.hasModifiedConfiguration)
        XCTAssertNil(model.plan)
    }

    @MainActor
    func testDeniedGrantIsReportedAsFailureAndKeepsConfiguration() async throws {
        let model = try await preparedModel()
        await model.planRestore()
        XCTAssertTrue(model.canApply)

        let provider = try XCTUnwrap(harness.provider)
        await provider.failNext()

        await model.apply()

        XCTAssertNotNil(model.errorMessage)
        if case .failure = model.outcome {
            // expected
        } else {
            XCTFail("Expected a failure outcome, got \(String(describing: model.outcome))")
        }
        XCTAssertTrue(model.hasModifiedConfiguration)
        XCTAssertNotNil(model.plan)
        XCTAssertNil(model.lastRestoreReceipt)
    }

    @MainActor
    func testPartialReceiptIsNotReportedAsSuccess() async throws {
        // Drive the service directly with a receipt whose reread is incomplete.
        let session = try await harness.service.makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first
        )
        let source = try harness.makeNativeBackupDirectory()
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: source,
                descriptorIndex: 0,
                target: instance,
                mergeSemantics: .preserveExtra,
                computeDiff: false
            )
        )
        let receipt = try await harness.service.executeRestore(session: session, plan: plan)
        XCTAssertTrue(receipt.isFullyVerified)

        let partial = AppRestoreExecutionReceipt(
            result: receipt.result,
            verifiedParts: Array(receipt.result.restoredParts.dropLast()),
            mismatchedParts: [receipt.result.restoredParts.last ?? ""],
            postRestoreIdentityVerified: true,
            rereadComplete: false
        )
        XCTAssertFalse(partial.isFullyVerified, "An incomplete reread must never be a full success")

        let mismatched = AppRestoreExecutionReceipt(
            result: receipt.result,
            verifiedParts: receipt.verifiedParts,
            mismatchedParts: [receipt.result.restoredParts.first ?? ""],
            postRestoreIdentityVerified: true,
            rereadComplete: true
        )
        XCTAssertFalse(
            mismatched.isFullyVerified,
            "A part whose reread digest does not match must never be a full success"
        )
    }

    @MainActor
    func testExactRestorePurgesAbsentPartsButKeepsProtectedEntries() async throws {
        let model = try await preparedModel()
        model.draft.mergeSemantics = .exactRestore
        await model.planRestore()
        let plan = try XCTUnwrap(model.plan)
        XCTAssertTrue(plan.partsToRestore.contains("Documents"))

        await model.apply()

        // A file that only exists live and is absent from the backup is purged by exactRestore.
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: harness.containerURL.appendingPathComponent("Documents/keep.txt").path
            )
        )
        // Protected container metadata is never purged.
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL
                .appendingPathComponent(AppPathSafety.containerMetadataFileName).path
        ))
    }

    @MainActor
    func testRecoverInterruptedRestoreReportsNoJournal() async throws {
        let model = try await preparedModel()
        await model.recoverInterruptedRestore()

        let result = try XCTUnwrap(model.recoveryResult)
        XCTAssertFalse(result.foundJournal)
        XCTAssertFalse(result.recovered)
    }
}

// MARK: - Offline Import / Export

final class AppToolboxOfflineImportExportTests: XCTestCase {
    private var harness: AppToolboxHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try AppToolboxHarness(name: "Offline", withProvider: false)
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    func testInspectStageAndExportWorkWithoutPrivateAccess() throws {
        let source = try harness.makeNativeBackupDirectory()
        let descriptors = try harness.service.inspectBackup(at: source)
        XCTAssertEqual(descriptors.count, 1)
        XCTAssertEqual(descriptors[0].bundleID, harness.bundleID)

        let staged = try harness.service.stageImport(descriptor: descriptors[0])
        XCTAssertEqual(staged.verifiedPartCount, staged.staged.restoredParts.count)
        XCTAssertTrue(staged.staged.restoredParts.contains("Documents"))

        let exported = try harness.service.exportArchive(
            from: staged.staged.dataPartRootURL,
            format: .zip,
            suggestedName: "fixture"
        )
        XCTAssertTrue(exported.verifiedByReread)
        XCTAssertGreaterThan(exported.entryCount, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: exported.archiveURL.path))

        harness.service.discardStagedImport(staged)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: staged.staged.stagingRootURL.path),
            "Discarding a staged import must remove it from disk"
        )
    }

    func testUnsafeArchiveEntryIsRejectedBeforeAnythingIsWritten() throws {
        // A tar containing a traversal entry must be refused before any file reaches disk.
        let entries = [
            ArchiveEntry(
                rawName: "../escape.txt",
                kind: .regularFile,
                size: 4,
                permissions: 0o644,
                data: Data("nope".utf8)
            )
        ]
        let tar = try ArchiveEngine.createTar(entries: entries)
        let url = harness.root.appendingPathComponent("evil.tar")
        try tar.write(to: url, options: .atomic)

        let destination = harness.root.appendingPathComponent("extract", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)

        XCTAssertThrowsError(
            try ArchiveEngine.extractMapped(
                from: url,
                allowedRootPaths: [destination.path]
            ) { clean in
                destination.appendingPathComponent(clean).path
            }
        ) { error in
            guard let engineError = error as? AppEngineError else {
                return XCTFail("Expected an AppEngineError, got \(error)")
            }
            if case .unsafeArchivePath = engineError {
                // expected
            } else {
                XCTFail("Expected unsafeArchivePath, got \(engineError)")
            }
        }

        let written = (try? FileManager.default.contentsOfDirectory(atPath: destination.path)) ?? []
        XCTAssertTrue(written.isEmpty, "A traversal entry must never be written")
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: harness.root.appendingPathComponent("escape.txt").path
            ),
            "No file may escape the allowed root"
        )
    }
}

// MARK: - Service Receipts

final class AppToolboxServiceReceiptTests: XCTestCase {
    private var harness: AppToolboxHarness!

    override func setUpWithError() throws {
        try super.setUpWithError()
        harness = try AppToolboxHarness(name: "Receipts")
    }

    override func tearDownWithError() throws {
        harness?.cleanup()
        harness = nil
        try super.tearDownWithError()
    }

    func testBackupReceiptIsRereadAndValidated() async throws {
        let session = try await harness.service.makeAuthorizedSession()
        let instance = try XCTUnwrap(try session.resolver.resolveAllInstances().first)

        let receipt = try await harness.service.createBackup(
            session: session,
            instance: instance,
            reason: nil,
            note: "unit",
            tolerateChangingSource: false
        )
        XCTAssertTrue(receipt.rereadManifestValid)
        XCTAssertTrue(receipt.manifest.parts.contains("Documents"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.backupURL.path))

        let state = try harness.service.backupHistory(session: session, instance: instance)
        XCTAssertTrue(state.hasBackup)
        XCTAssertEqual(state.records.first?.manifest.parts, receipt.manifest.parts)
    }

    func testSessionGrantIsAlwaysReleased() async throws {
        let provider = try XCTUnwrap(harness.provider)
        let before = await provider.released

        _ = try await harness.service.withAuthorizedSession { _ in 42 }
        let afterFirst = await provider.released
        XCTAssertEqual(afterFirst, before + 1)

        do {
            _ = try await harness.service.withAuthorizedSession { _ -> Int in
                throw AppEngineError.cancelled
            }
            XCTFail("Expected the body error to propagate")
        } catch {
            let afterSecond = await provider.released
            XCTAssertEqual(afterSecond, before + 2, "A grant must be released even when the body throws")
        }
    }

    func testCacheScanReportsRealSizes() async throws {
        let session = try await harness.service.makeAuthorizedSession()
        let outcome = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest()
        )
        XCTAssertFalse(outcome.report.entries.isEmpty)
        XCTAssertGreaterThan(outcome.report.totalReclaimableAllocatedBytes, 0)
        XCTAssertTrue(outcome.report.entries.allSatisfy { !$0.excluded })
    }

    func testExcludedBundleIsNeverDeleted() async throws {
        let session = try await harness.service.makeAuthorizedSession()
        let exclusions = CacheExclusionPolicy(excludedBundleIDs: [harness.bundleID])
        let scan = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(exclusions: exclusions)
        )
        let entries = scan.report.entries
        XCTAssertFalse(entries.isEmpty)
        XCTAssertTrue(entries.allSatisfy(\.excluded))

        let cleaned = try await harness.service.cleanCaches(
            session: session,
            request: AppCacheCleanRequest(entries: entries, exclusions: exclusions),
            rescan: AppCacheScanRequest(exclusions: exclusions)
        )
        XCTAssertTrue(cleaned.result.deletedItemCount == 0, "Excluded entries must never be deleted")
        XCTAssertFalse(cleaned.isFullyCleaned, "Skipped excluded entries are not a full success")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL.appendingPathComponent("Library/Caches/blob.bin").path
        ))
    }
}
