// SPDX-License-Identifier: GPL-3.0-only
//
// AppToolboxTests.swift
// Focused ViewModel/service tests for the Toolbox App Directory, Data & Backups and Cleaner pages.
// Every case runs the real app management engines against temporary fixture roots; no device access is faked.

import Darwin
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

    init(
        roots: AppContainerRoots,
        crashLogPaths: [String] = [],
        crashLogUnavailableReason: String? = nil,
        appDataLease: (any AccessLease)? = nil,
        crashLogLease: (any AccessLease)? = nil
    ) {
        var grant = AppAuthorizedRootGrant(
            roots: roots,
            access: DirectPosixContainerAccess(),
            crashLogPaths: crashLogPaths,
            protectedSystemPrefixes: [],
            crashLogUnavailableReason: crashLogUnavailableReason
        )
        grant.appDataLease = appDataLease
        grant.crashLogLease = crashLogLease
        self.grant = grant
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
            // Not "containers/...": on case-insensitive
            // APFS (simulator) that merges into the data
            // tree's "Containers/..." above, so the bundle
            // fixture create/write ENOTDIRs instead of
            // building a second, distinct tree. On device
            // the roots differ by prefix (/var/containers
            // vs /var/mobile/Containers); under one fixture
            // root they need non-colliding names.
            bundleRoot: root.appendingPathComponent("BundleContainers/Bundle/Application", isDirectory: true).path,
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
        XCTAssertEqual(
            model.staged?.staged.restoredParts,
            ["Documents", "Library"])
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

    /// Stage 24: the plain-path (no App Data lease) resolver
    /// omits identity-unreadable containers exactly like the FD
    /// enumeration did before stage 23. They must count as
    /// limited containers with no entry row, so the scan reads
    /// incomplete and an intent clean neither calls an unknown
    /// bundle not-found nor a known bundle fully cleaned while
    /// such a container may belong to either.
    func testIntentCleanAppPlainPathIdentityUnreadableIsPartial()
        async throws
    {
        try FileManager.default.createDirectory(
            at: harness.applicationDataRoot
                .appendingPathComponent(UUID().uuidString),
            withIntermediateDirectories: true)
        let session = try await harness.service
            .makeAuthorizedSession()
        let scan = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        await harness.service.releaseSession(session)
        XCTAssertEqual(scan.report.limitedContainers, 1,
                       "identity-unreadable container counts limited")
        // Plain path omits the orphan: no row names it, the
        // limited count is the unnamed remainder.
        XCTAssertTrue(scan.report.entries.allSatisfy { !$0.limited },
                      "no entry row names the orphan container")
        XCTAssertFalse(scan.report.completed)

        let backend = AppToolboxIntentBackend(
            service: harness.service)
        do {
            _ = try await backend.cleanAppCaches(
                bundleID: "com.example.missing")
            XCTFail("unknown bundle must not succeed")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("hidden container: partial, not \(error)")
                return
            }
        }
        do {
            _ = try await backend.cleanAppCaches(
                bundleID: harness.bundleID)
            XCTFail("hidden container must not read fully cleaned")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("expected partial, got \(error)")
                return
            }
        }
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: harness.containerURL
                    .appendingPathComponent(
                        "Library/Caches/blob.bin").path),
            "known cache still cleans before the partial verdict")
    }

    /// Stage 25: a stray non-UUID directory/file under the App
    /// Data root is not an app container (FD enumeration filters
    /// it before counting). Counting it identity-unreadable on
    /// the plain path made every scan incomplete and every
    /// intent clean partial forever.
    func testPlainScanStrayNonContainerDoesNotPoison()
        async throws
    {
        try FileManager.default.createDirectory(
            at: harness.applicationDataRoot
                .appendingPathComponent("not-a-container"),
            withIntermediateDirectories: true)
        try Data("stray".utf8).write(
            to: harness.applicationDataRoot
                .appendingPathComponent("stray.bin"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let scan = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        await harness.service.releaseSession(session)
        XCTAssertEqual(scan.report.limitedContainers, 0)
        XCTAssertTrue(scan.report.completed)
    }

    /// Stage 25: loop-scoped `defer` held every visited
    /// directory/file descriptor until the walk returned
    /// (EMFILE on wide trees). A tree with more directories and
    /// files than a tight descriptor budget still measures,
    /// lists, and hashes completely.
    func testWideTreeWalkClosesDescriptorsPerItem() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<300 {
            let dir = root.appendingPathComponent("d\(index)")
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(
                to: dir.appendingPathComponent("f.bin"))
        }
        var seen = Set<FileIdentityKey>()
        let measure = HardLinkDeduplicatingWalker.measureTree(
            at: root.path, seenIdentities: &seen)
        XCTAssertEqual(measure.fileCount, 300)
        XCTAssertEqual(measure.inaccessibleCount, 0)
        XCTAssertFalse(measure.cancelled)
        let paths = try TreeSignatureEngine.sortedRelativePaths(
            at: root.path)
        XCTAssertEqual(paths.count, 600)
        let signature = try TreeSignatureEngine
            .treeContentSignature(at: root.path)
        XCTAssertTrue(signature.exists)
        XCTAssertEqual(signature.listing.count, 600)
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

        // The native fixture declares exactRestore by
        // default (stage 59), so flip away from it.
        XCTAssertEqual(model.draft.mergeSemantics, .exactRestore)
        model.draft.mergeSemantics = .preserveExtra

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

final class CacheScannerFDTests: XCTestCase {
    @MainActor
    func testFDEnumerateScanAndClean() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-fd-cleaner-\(UUID().uuidString)")
        let containerName = UUID().uuidString
        let container = root.appendingPathComponent(containerName)
        let caches = container.appendingPathComponent("Library/Caches")
        try FileManager.default.createDirectory(
            at: caches, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let metadata: [String: Any] = [
            "MCMMetadataIdentifier": "com.example.fdapp"
        ]
        let metadataData = try PropertyListSerialization.data(
            fromPropertyList: metadata, format: .binary, options: 0)
        try metadataData.write(to: container.appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist"))
        try Data(repeating: 7, count: 4096).write(
            to: caches.appendingPathComponent("blob.bin"))
        // Identity-unreadable container (0.3.7): scanned by
        // UUID as an unknown app, limited, never selected by
        // default — not silently skipped (device 419/419).
        let orphanName = UUID().uuidString
        let orphan = root.appendingPathComponent(orphanName)
        let orphanCaches = orphan.appendingPathComponent(
            "Library/Caches")
        try FileManager.default.createDirectory(
            at: orphanCaches, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 2048).write(
            to: orphanCaches.appendingPathComponent("blob.bin"))
        // Non-UUID directory: not a container, neither counted
        // as listed nor probed.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("NotAContainer"),
            withIntermediateDirectories: true)

        let grant = try DirectoryGrant(
            source: .auto, url: root, directory: [])
        let lease = DirectoryWorkspace(
            grant: grant, actions: Set(AccessAction.allCases),
            lifetime: .seconds(600))
        await lease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        XCTAssertEqual(enumeration.listedContainers, 2)
        XCTAssertEqual(enumeration.identityUnreadable, 0)
        XCTAssertEqual(enumeration.unidentifiedContainers, 1)
        XCTAssertEqual(
            Set(enumeration.instances.map(\.bundleID)),
            ["com.example.fdapp", orphanName.lowercased()])
        let unknown = try XCTUnwrap(enumeration.instances.first {
            $0.metadataSource == .directoryName
        })
        XCTAssertEqual(unknown.bundleID, orphanName.lowercased())

        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(report.checkedContainers, 2)
        XCTAssertEqual(report.entries.count, 2)
        let knownEntry = try XCTUnwrap(report.entries.first {
            $0.bundleID == "com.example.fdapp"
        })
        XCTAssertFalse(knownEntry.limited)
        XCTAssertGreaterThan(knownEntry.cacheLogicalBytes, 0)
        let unknownEntry = try XCTUnwrap(report.entries.first {
            $0.bundleID == orphanName.lowercased()
        })
        XCTAssertTrue(unknownEntry.limited)
        XCTAssertFalse(unknownEntry.identityVerified)
        XCTAssertTrue(knownEntry.identityVerified)
        XCTAssertFalse(unknownEntry.selectedByDefault)
        XCTAssertGreaterThan(unknownEntry.cacheLogicalBytes, 0)
        XCTAssertFalse(report.completed)

        // Gate L2: isolate the identityVerified flag on the
        // FD side too — the scanned unknown row is also
        // limited, so forge a limited=false copy carrying
        // the same real container identity and snapshots;
        // identityVerified=false must be the sole reason
        // cleanFD skips it.
        XCTAssertNotNil(unknownEntry.containerIdentity)
        XCTAssertFalse(unknownEntry.targetSnapshots.isEmpty)
        let forgedUnverified = CacheScanEntry(
            id: unknownEntry.id, kind: unknownEntry.kind,
            instanceID: unknownEntry.instanceID,
            bundleID: unknownEntry.bundleID,
            displayName: unknownEntry.displayName,
            containerPath: unknownEntry.containerPath,
            containerIdentity: unknownEntry.containerIdentity,
            targetSnapshots: unknownEntry.targetSnapshots,
            cacheLogicalBytes: unknownEntry.cacheLogicalBytes,
            cacheAllocatedBytes:
                unknownEntry.cacheAllocatedBytes,
            tempLogicalBytes: unknownEntry.tempLogicalBytes,
            tempAllocatedBytes: unknownEntry.tempAllocatedBytes,
            cacheKnown: unknownEntry.cacheKnown,
            tempKnown: unknownEntry.tempKnown,
            limited: false, excluded: false,
            selectedByDefault: true, identityVerified: false)
        let forgedResult = await scanner.cleanFD(
            appDataLease: lease, entries: [forgedUnverified],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(forgedResult.cleanedEntryIDs.isEmpty)
        XCTAssertTrue(
            forgedResult.skippedInvalidIDs
                .contains(unknownEntry.id),
            "\(forgedResult.skippedInvalidIDs)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: orphanCaches
                .appendingPathComponent("blob.bin").path),
            "unverified identity must never be cleaned (FD)")

        // Full entry list (audit G1/A5): cleanFD hard-skips
        // the unknown container; its blob survives.
        let result = await scanner.cleanFD(
            appDataLease: lease,
            entries: report.entries,
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertEqual(result.cleanedEntryIDs, [knownEntry.id])
        XCTAssertTrue(
            result.skippedInvalidIDs.contains(unknownEntry.id),
            "\(result.skippedInvalidIDs)")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: caches.appendingPathComponent("blob.bin").path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: orphanCaches
                .appendingPathComponent("blob.bin").path),
            "unknown container must never be cleaned")

        // Excluding the unknown UUID must not launder it
        // into a completed scan (audit G1).
        let excludedReport = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(
                excludedBundleIDs: [orphanName.lowercased()]),
            minimumDisplayBytes: 0)
        XCTAssertFalse(excludedReport.completed)
        XCTAssertGreaterThanOrEqual(
            excludedReport.limitedContainers, 1)
        await lease.close()
    }

    /// Scan-side main-entry exclusion mirrors clean per
    /// target: a protected prefix at a clean target
    /// (`…/tmp`) or above it but below the container
    /// (`…/Library`) excludes the entry at scan time in
    /// both scanners — neither the container check nor
    /// the strictly-under reverse check sees those, so
    /// the row scanned selectable/reclaimable and only
    /// failed at delete time. A protected path elsewhere
    /// in the container excludes nothing.
    @MainActor
    func testScanMainEntryTargetPrefixExcludedPlainAndFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "tmp/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(
            enumeration.instances.first)

        for suffix in ["/Library", "/tmp",
                       "/Library/Caches/keep"] {
            let policy = CacheExclusionPolicy(
                protectedPathPrefixes: [container.path + suffix])
            let fdReport = await CacheScanner().scanFD(
                appDataLease: lease, instances: [instance],
                exclusions: policy, minimumDisplayBytes: 0)
            let fdEntry = try XCTUnwrap(fdReport.entries.first)
            XCTAssertTrue(
                fdEntry.excluded, "FD suffix \(suffix)")
            XCTAssertFalse(fdEntry.selectedByDefault)
            XCTAssertEqual(fdReport.excludedCount, 1)
            XCTAssertEqual(fdReport.limitedContainers, 0)
            XCTAssertTrue(fdReport.completed)
            XCTAssertEqual(
                fdReport.totalReclaimableAllocatedBytes, 0)

            let plainReport = CacheScanner().scan(
                instances: [instance], exclusions: policy)
            let plainEntry = try XCTUnwrap(
                plainReport.entries.first {
                    $0.kind == .appCacheAndTemp
                })
            XCTAssertTrue(
                plainEntry.excluded, "plain suffix \(suffix)")
            XCTAssertFalse(plainEntry.selectedByDefault)
            XCTAssertEqual(plainReport.excludedCount, 1)
            XCTAssertEqual(plainReport.limitedContainers, 0)
            XCTAssertTrue(plainReport.completed)
            XCTAssertEqual(
                plainReport.totalReclaimableAllocatedBytes, 0)
        }

        // Control: protected elsewhere in the container is
        // not purged with Caches/tmp — no exclusion.
        let control = CacheExclusionPolicy(
            protectedPathPrefixes: [
                container.path + "/Documents/keep"
            ])
        let fdControl = await CacheScanner().scanFD(
            appDataLease: lease, instances: [instance],
            exclusions: control, minimumDisplayBytes: 0)
        let fdControlEntry = try XCTUnwrap(
            fdControl.entries.first)
        XCTAssertFalse(fdControlEntry.excluded)
        XCTAssertTrue(fdControlEntry.selectedByDefault)
        XCTAssertGreaterThan(
            fdControl.totalReclaimableAllocatedBytes, 0)
        let plainControl = CacheScanner().scan(
            instances: [instance], exclusions: control)
        let plainControlEntry = try XCTUnwrap(
            plainControl.entries.first {
                $0.kind == .appCacheAndTemp
            })
        XCTAssertFalse(plainControlEntry.excluded)
        await lease.close()
    }

    /// FD crash scan carries the same protected check as
    /// the plain crash scan and cleanFD: a protected
    /// prefix at/above CrashReporter or inside it marks
    /// the entry excluded (never selectable/reclaimable),
    /// counts excluded, and does not poison `completed`.
    @MainActor
    func testScanFDCrashLogProtectedExcluded() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let crashDir = root.appendingPathComponent(
            "CrashReporter", isDirectory: true)
        try FileManager.default.createDirectory(
            at: crashDir, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 4096).write(
            to: crashDir.appendingPathComponent("a.crash"))
        let crashGrant = try DirectoryGrant(
            source: .auto, url: crashDir, directory: [])
        let crashLease = DirectoryWorkspace(
            grant: crashGrant,
            actions: Set(AccessAction.allCases),
            lifetime: .seconds(600))
        await crashLease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)

        for prefix in [
            AppCrashLogLocation.directoryPath,
            AppCrashLogLocation.directoryPath + "/keep",
            "/private/var/mobile/Library/Logs",
        ] {
            let policy = CacheExclusionPolicy(
                protectedPathPrefixes: [prefix])
            let outcome = await CacheScanner.crashLogEntryFD(
                lease: crashLease, isLeaf: true,
                exclusions: policy)
            let entry = try XCTUnwrap(outcome.entry)
            XCTAssertTrue(entry.excluded, "prefix \(prefix)")
            XCTAssertFalse(entry.selectedByDefault)
            XCTAssertFalse(entry.limited)

            let report = await CacheScanner().scanFD(
                appDataLease: lease,
                crashLogLease: crashLease,
                crashLogLeaseIsLeaf: true,
                instances: enumeration.instances,
                exclusions: policy, minimumDisplayBytes: 0)
            let crash = try XCTUnwrap(
                report.entries.first { $0.kind == .crashLogs })
            XCTAssertTrue(crash.excluded, "prefix \(prefix)")
            XCTAssertFalse(crash.selectedByDefault)
            XCTAssertEqual(report.excludedCount, 1)
            XCTAssertEqual(report.limitedContainers, 0)
            XCTAssertTrue(report.completed)
            // Only the app cache is reclaimable; the crash
            // bytes stay out of the total.
            let app = try XCTUnwrap(
                report.entries.first {
                    $0.kind == .appCacheAndTemp
                })
            XCTAssertEqual(
                report.totalReclaimableAllocatedBytes,
                app.totalAllocatedBytes)
        }

        // Control: no policy, crash row selectable as before.
        let control = await CacheScanner.crashLogEntryFD(
            lease: crashLease, isLeaf: true)
        let controlEntry = try XCTUnwrap(control.entry)
        XCTAssertFalse(controlEntry.excluded)
        XCTAssertTrue(controlEntry.selectedByDefault)
        await crashLease.close()
        await lease.close()
    }

    /// Plain crash scan mirrors the FD scan above: a
    /// protected prefix at/above the crash directory or
    /// inside it lands as an excluded entry counted in
    /// `excludedCount` — never dropped, which left no
    /// entry and no count as if crash logs had been
    /// checked and found empty. Excluded + limited is a
    /// designed skip and does not poison `completed`.
    func testScanPlainCrashLogProtectedExcluded() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-plain-crash-excluded-\(UUID().uuidString)")
        let crashDir = root.appendingPathComponent(
            "CrashReporter", isDirectory: true)
        try FileManager.default.createDirectory(
            at: crashDir, withIntermediateDirectories: true)
        try Data(repeating: 3, count: 4096).write(
            to: crashDir.appendingPathComponent("a.crash"))
        defer { try? FileManager.default.removeItem(at: root) }

        for prefix in [
            crashDir.path,
            crashDir.path + "/keep",
            root.path,
        ] {
            let policy = CacheExclusionPolicy(
                protectedPathPrefixes: [prefix])
            let report = CacheScanner().scan(
                instances: [], crashLogPaths: [crashDir.path],
                exclusions: policy)
            let crash = try XCTUnwrap(
                report.entries.first { $0.kind == .crashLogs },
                "prefix \(prefix)")
            XCTAssertTrue(crash.excluded, "prefix \(prefix)")
            XCTAssertFalse(crash.selectedByDefault)
            XCTAssertFalse(crash.limited)
            XCTAssertGreaterThan(crash.totalLogicalBytes, 0)
            XCTAssertEqual(report.excludedCount, 1)
            XCTAssertEqual(report.limitedContainers, 0)
            XCTAssertTrue(report.completed)
            XCTAssertEqual(
                report.totalReclaimableAllocatedBytes, 0)
            XCTAssertEqual(
                report.totalReclaimableLogicalBytes, 0)
            // The excluded row cleans nothing, grant or not.
            let cleaned = CacheScanner().clean(
                entries: [crash], exclusions: policy,
                allowedCrashLogPaths: [crashDir.path])
            XCTAssertEqual(cleaned.skippedExcludedIDs, [crash.id])
            XCTAssertTrue(cleaned.cleanedEntryIDs.isEmpty)
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: crashDir.appendingPathComponent(
                    "a.crash").path))
        }

        // Excluded + limited (dangling symlink ancestry):
        // entry present and counted, `completed` stands.
        let crashLink = root.appendingPathComponent("CrashLink")
        try FileManager.default.createSymbolicLink(
            at: crashLink,
            withDestinationURL: root.appendingPathComponent(
                "missing-target"))
        let limitedReport = CacheScanner().scan(
            instances: [], crashLogPaths: [crashLink.path],
            exclusions: CacheExclusionPolicy(
                protectedPathPrefixes: [crashLink.path]))
        let limitedCrash = try XCTUnwrap(
            limitedReport.entries.first { $0.kind == .crashLogs })
        XCTAssertTrue(limitedCrash.excluded)
        XCTAssertTrue(limitedCrash.limited)
        XCTAssertFalse(limitedCrash.selectedByDefault)
        XCTAssertEqual(limitedReport.excludedCount, 1)
        XCTAssertEqual(limitedReport.limitedContainers, 0)
        XCTAssertTrue(limitedReport.completed)

        // Control: no policy, crash row selectable as before.
        let control = CacheScanner().scan(
            instances: [], crashLogPaths: [crashDir.path])
        let controlEntry = try XCTUnwrap(
            control.entries.first { $0.kind == .crashLogs })
        XCTAssertFalse(controlEntry.excluded)
        XCTAssertTrue(controlEntry.selectedByDefault)
        XCTAssertEqual(control.excludedCount, 0)
        XCTAssertGreaterThan(
            control.totalReclaimableLogicalBytes, 0)
    }

    /// Shared identity parser (audit G3/A7): plist blob,
    /// multiline identifier: text, plain + trailing NUL,
    /// garbage rejected.
    func testContainerIdentityParserShapes() throws {
        let plist = try PropertyListSerialization.data(
            fromPropertyList: [
                "MCMMetadataIdentifier": "com.example.plist"
            ], format: .binary, options: 0)
        XCTAssertEqual(
            AppPathSafety.containerIdentity(from: plist),
            "com.example.plist")
        XCTAssertEqual(
            AppPathSafety.containerIdentity(from: Data(
                "version: 1\nidentifier: com.example.text\nother: x\n"
                    .utf8)),
            "com.example.text")
        var plain = Data("com.example.plain".utf8)
        plain.append(contentsOf: [0, 0, 0])
        XCTAssertEqual(
            AppPathSafety.containerIdentity(from: plain),
            "com.example.plain")
        XCTAssertNil(AppPathSafety.containerIdentity(
            from: Data("bplist00\u{1}\u{2} not an identity!!".utf8)))
        XCTAssertNil(AppPathSafety.containerIdentity(
            from: Data("identifier: not valid!!\n".utf8)))
        // CRLF: trailing \r must not poison the identifier.
        XCTAssertEqual(
            AppPathSafety.containerIdentity(from: Data(
                "version: 1\r\nidentifier: com.example.crlf\r\n"
                    .utf8)),
            "com.example.crlf")
        // Dotless garbage and a plist without a valid
        // identifier are verdicts, never text-parsed.
        XCTAssertNil(AppPathSafety.containerIdentity(
            from: Data("bplist00".utf8)))
        XCTAssertNil(AppPathSafety.containerIdentity(
            from: Data("dotlessgarbage".utf8)))
        let noIdentifier = try PropertyListSerialization.data(
            fromPropertyList: ["Other": "identifier: com.example.x"],
            format: .xml, options: 0)
        XCTAssertNil(AppPathSafety.containerIdentity(
            from: noIdentifier))
    }

    /// Audit R2: an excluded unknown container counts once in
    /// hiddenLimitedCount / mergedReport (not twice, not
    /// swallowed), and pre-0.3.7 entries without
    /// identityVerified decode as verified.
    @MainActor
    func testExcludedUnknownCountsOnceAndCodableBackCompat()
        throws
    {
        func entry(
            _ id: String, limited: Bool, excluded: Bool,
            verified: Bool,
            kind: CacheTargetKind = .appCacheAndTemp,
            rowID: String? = nil
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: rowID ?? id, kind: kind, instanceID: id,
                bundleID: verified ? "com.example.\(id)" : id,
                displayName: id, containerPath: "/tmp/\(id)",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 0, cacheAllocatedBytes: 0,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: limited, excluded: excluded,
                selectedByDefault: false,
                customRelativePath: kind == .appCacheAndTemp
                    ? nil : "Library/Custom",
                identityVerified: verified)
        }
        let unknown = entry(
            "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            limited: true, excluded: true, verified: false)
        let report = CacheScanReport(
            entries: [unknown], checkedContainers: 1,
            limitedContainers: 1, excludedCount: 1,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false)
        XCTAssertEqual(
            AppToolboxIntentBackend.hiddenLimitedCount(
                in: report), 1,
            "excluded unknown counted once, not twice")
        let merged = CleanerViewModel.mergedReport(
            previous: report, cleanedEntryIDs: [],
            rescan: report)
        XCTAssertEqual(merged.limitedContainers, 1)
        // Unnamed remainder still adds on top of the unknown.
        let withRemainder = CacheScanReport(
            entries: [unknown], checkedContainers: 2,
            limitedContainers: 2, excludedCount: 1,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false)
        XCTAssertEqual(
            AppToolboxIntentBackend.hiddenLimitedCount(
                in: withRemainder), 2)
        // Gate stage 3: one unknown container with an app row
        // plus a custom row is one hidden container, not two
        // (the scanners count both limited rows in
        // limitedContainers, hence 2 there). An unnamed
        // remainder on top still adds exactly one.
        let unknownCustom = entry(
            "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            limited: true, excluded: true, verified: false,
            kind: .customDirectory,
            rowID: "custom:AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA")
        let appPlusCustom = CacheScanReport(
            entries: [unknown, unknownCustom],
            checkedContainers: 1,
            limitedContainers: 2, excludedCount: 2,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false)
        XCTAssertEqual(
            AppToolboxIntentBackend.hiddenLimitedCount(
                in: appPlusCustom), 1,
            "app + custom rows of one unknown container count once")
        let appPlusCustomRemainder = CacheScanReport(
            entries: [unknown, unknownCustom],
            checkedContainers: 2,
            limitedContainers: 3, excludedCount: 2,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false)
        XCTAssertEqual(
            AppToolboxIntentBackend.hiddenLimitedCount(
                in: appPlusCustomRemainder), 2)
        // Codable back-compat: strip identityVerified.
        let known = entry(
            "known", limited: false, excluded: false,
            verified: true)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: JSONEncoder().encode(known))
                as? [String: Any])
        object.removeValue(forKey: "identityVerified")
        let decoded = try JSONDecoder().decode(
            CacheScanEntry.self,
            from: JSONSerialization.data(
                withJSONObject: object))
        XCTAssertTrue(decoded.identityVerified)
    }

    /// Audit R2: plain-path clean hard-blocks an
    /// identity-unverified entry even when limited is false
    /// (defense in depth, independent of the limited flag).
    /// Gate L2: the entry carries a real container identity
    /// and valid target snapshots, so identityVerified=false
    /// is the sole rejection reason — a verified twin of the
    /// same entry cleans, proving nothing else blocked it.
    func testPlainCleanHardBlocksUnknownIdentity() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
        let caches = root.appendingPathComponent("Library/Caches")
        let tmp = root.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(
            at: caches, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blob = caches.appendingPathComponent("blob.bin")
        try Data(repeating: 3, count: 128).write(to: blob)
        let canonicalRoot = AppPathSafety.canonicalPath(root.path)
        func stat(_ path: String) throws -> PosixStat {
            try XCTUnwrap(try? PosixStat.lstat(path: path).get())
        }
        let rootStat = try stat(canonicalRoot)
        func snapshot(
            _ relative: String
        ) throws -> CacheTargetSnapshot {
            let path = canonicalRoot + "/" + relative
            let targetStat = try stat(path)
            return CacheTargetSnapshot(
                path: path, relativePath: relative,
                existed: true, identityKnown: true,
                device: targetStat.device,
                inode: targetStat.inode,
                fileTypeMode: targetStat.fileType)
        }
        let unknownBundleID = UUID().uuidString.lowercased()
        func entry(identityVerified: Bool) throws -> CacheScanEntry {
            CacheScanEntry(
                id: "cache:unknown:\(canonicalRoot)",
                kind: .appCacheAndTemp, instanceID: "unknown",
                bundleID: unknownBundleID,
                displayName: "unknown",
                containerPath: canonicalRoot,
                containerIdentity: ContainerFileIdentity(
                    device: rootStat.device, inode: rootStat.inode,
                    mode: rootStat.mode,
                    canonicalPath: canonicalRoot),
                targetSnapshots: [
                    try snapshot("Library/Caches"),
                    try snapshot("tmp")
                ],
                cacheLogicalBytes: 128, cacheAllocatedBytes: 128,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true,
                identityVerified: identityVerified)
        }
        let unverified = try entry(identityVerified: false)
        let result = CacheScanner().clean(entries: [unverified])
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertTrue(
            result.skippedInvalidIDs.contains(unverified.id),
            "\(result.skippedInvalidIDs)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: blob.path),
            "unverified identity must never be cleaned")
        // Control: the identical entry with a verified
        // identity cleans — the flag was the only blocker.
        let verified = try entry(identityVerified: true)
        let control = CacheScanner().clean(entries: [verified])
        XCTAssertEqual(control.cleanedEntryIDs, [verified.id],
                       "\(control.failures)")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: blob.path))
    }

    /// Gate stage 27: a container replaced since enumeration
    /// (carried identity no longer matches the child descriptor)
    /// must scan limited/incomplete, never known, selected, and
    /// reclaimable under the old identity clean must reject.
    @MainActor
    func testScanFDContainerIdentityMismatchIsLimited()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Media", isDirectory: true),
            withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let enumerated = try XCTUnwrap(
            enumeration.instances.first)
        let stale = AppInstance(
            deviceID: enumerated.deviceID,
            bundleID: enumerated.bundleID,
            displayName: enumerated.displayName,
            origin: enumerated.origin,
            containerKind: enumerated.containerKind,
            dataContainerPath: enumerated.dataContainerPath,
            dataIdentity: ContainerFileIdentity(
                device: 1, inode: 2, mode: 0,
                canonicalPath: enumerated.dataContainerPath),
            metadataSource: enumerated.metadataSource)
        let report = await CacheScanner().scanFD(
            appDataLease: lease, instances: [stale],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        XCTAssertTrue(entry.limited)
        XCTAssertFalse(entry.selectedByDefault)
        XCTAssertFalse(report.completed)
        XCTAssertEqual(report.totalReclaimableLogicalBytes, 0)
        XCTAssertEqual(report.totalReclaimableAllocatedBytes, 0)
        await lease.close()
    }

    /// Gate stage 28: the plain-path scan must verify a carried
    /// identity exactly like the FD scan (stage 27). A replaced
    /// container measured under the old bundle ID with a fresh
    /// identity, so clean purged the new occupant as the old app.
    func testPlainScanContainerIdentityMismatchIsLimited()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-plain-mismatch-\(UUID().uuidString)")
        let container = root.appendingPathComponent(
            "UUID-1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Caches", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "tmp", isDirectory: true),
            withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        defer { try? FileManager.default.removeItem(at: root) }
        let stale = AppInstance(
            bundleID: "com.example.stale", displayName: "Stale",
            origin: .native,
            dataContainerPath: container.path,
            dataIdentity: ContainerFileIdentity(
                device: 1, inode: 2, mode: 0,
                canonicalPath: container.path))
        let custom = CacheCustomTarget(
            bundleID: stale.bundleID, instanceID: stale.id,
            appName: stale.displayName,
            containerPath: container.path,
            relativePath: "Library/Media", isFile: false)
        let report = CacheScanner().scan(
            instances: [stale], customTargets: [custom])
        XCTAssertEqual(report.entries.count, 2)
        for entry in report.entries {
            XCTAssertTrue(entry.limited)
            XCTAssertFalse(entry.selectedByDefault)
            XCTAssertEqual(entry.totalLogicalBytes, 0)
        }
        XCTAssertFalse(report.completed)
        XCTAssertEqual(report.totalReclaimableLogicalBytes, 0)
        XCTAssertEqual(report.totalReclaimableAllocatedBytes, 0)
    }

    /// Gate stage 29: no carried identity is not a verified
    /// identity. Plain and FD scans adopted the fresh identity
    /// for a nil-identity instance, pairing the old bundle ID
    /// with whatever container sat at the path by scan time —
    /// measured, selected, completed, and purged as the old app.
    @MainActor
    func testScanNilCarriedIdentityIsLimitedPlainAndFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let enumerated = try XCTUnwrap(
            enumeration.instances.first)
        XCTAssertNotNil(enumerated.dataIdentity)
        let unidentified = AppInstance(
            deviceID: enumerated.deviceID,
            bundleID: enumerated.bundleID,
            displayName: enumerated.displayName,
            origin: enumerated.origin,
            containerKind: enumerated.containerKind,
            dataContainerPath: enumerated.dataContainerPath,
            dataIdentity: nil,
            metadataSource: enumerated.metadataSource)

        let fdReport = await CacheScanner().scanFD(
            appDataLease: lease, instances: [unidentified],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let fdEntry = try XCTUnwrap(fdReport.entries.first)
        XCTAssertTrue(fdEntry.limited)
        XCTAssertFalse(fdEntry.selectedByDefault)
        XCTAssertEqual(fdEntry.totalLogicalBytes, 0)
        XCTAssertFalse(fdReport.completed)
        XCTAssertEqual(fdReport.totalReclaimableLogicalBytes, 0)

        let plainReport = CacheScanner().scan(
            instances: [unidentified])
        let plainEntry = try XCTUnwrap(
            plainReport.entries.first)
        XCTAssertTrue(plainEntry.limited)
        XCTAssertFalse(plainEntry.selectedByDefault)
        XCTAssertEqual(plainEntry.totalLogicalBytes, 0)
        XCTAssertFalse(plainReport.completed)
        XCTAssertEqual(
            plainReport.totalReclaimableLogicalBytes, 0)
        await lease.close()
    }

    /// Gate stage 29: a skipped invalid custom target was not
    /// checked, so neither scan may read completed over it.
    @MainActor
    func testInvalidCustomTargetScanIsIncomplete()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(
            enumeration.instances.first)
        let invalid = CacheCustomTarget(
            bundleID: instance.bundleID,
            instanceID: instance.id,
            appName: instance.displayName,
            containerPath: container.path,
            relativePath: "Library/Preferences",
            isFile: false)

        let plainReport = CacheScanner().scan(
            instances: [instance], customTargets: [invalid])
        XCTAssertFalse(plainReport.completed)
        XCTAssertTrue(plainReport.entries.allSatisfy {
            $0.kind == .appCacheAndTemp
        })

        let fdCustom = await CacheScanner()
            .scanCustomTargetsFD(
                appDataLease: lease, instances: [instance],
                customTargets: [invalid],
                exclusions: CacheExclusionPolicy())
        XCTAssertTrue(fdCustom.entries.isEmpty)
        XCTAssertTrue(fdCustom.incomplete)
        await lease.close()
    }

    /// Gate stage 29: duplicate instance/custom rows (incl.
    /// case-variant custom spellings, the same target on APFS)
    /// must not double-count totals or mint duplicate IDs.
    @MainActor
    func testDuplicateRowsDoNotDoubleCount() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Media", isDirectory: true),
            withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Media/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(
            enumeration.instances.first)

        let fdReport = await CacheScanner().scanFD(
            appDataLease: lease,
            instances: [instance, instance],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(fdReport.entries.count, 1)
        XCTAssertEqual(fdReport.checkedContainers, 1)

        func custom(_ relative: String) -> CacheCustomTarget {
            CacheCustomTarget(
                bundleID: instance.bundleID,
                instanceID: instance.id,
                appName: instance.displayName,
                containerPath: container.path,
                relativePath: relative, isFile: false)
        }
        let fdCustom = await CacheScanner()
            .scanCustomTargetsFD(
                appDataLease: lease,
                instances: [instance, instance],
                customTargets: [
                    custom("Library/Media"),
                    custom("Library/media"),
                    custom("Library/Media")
                ],
                exclusions: CacheExclusionPolicy())
        XCTAssertEqual(fdCustom.entries.count, 1)
        XCTAssertFalse(fdCustom.incomplete)
        await lease.close()
    }

    /// Gate stage 32: a file and a directory custom target for
    /// the same relative path both survive deduplication (only
    /// one matches the on-disk type), so their entry IDs must
    /// differ by kind; and the FD and plain scanners must mint
    /// the same ID for the same entry (canonical container
    /// suffix), or a merged rescan across scan routes keeps a
    /// stale row beside its replacement.
    @MainActor
    func testCustomKindIDsUniqueAndScanRoutesAgreeOnIDs()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Media", isDirectory: true),
            withIntermediateDirectories: true)
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Media/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(
            enumeration.instances.first)
        func custom(isFile: Bool) -> CacheCustomTarget {
            CacheCustomTarget(
                bundleID: instance.bundleID,
                instanceID: instance.id,
                appName: instance.displayName,
                containerPath: container.path,
                relativePath: "Library/Media", isFile: isFile)
        }
        let targets = [custom(isFile: true), custom(isFile: false)]
        let fdCustom = await CacheScanner()
            .scanCustomTargetsFD(
                appDataLease: lease, instances: [instance],
                customTargets: targets,
                exclusions: CacheExclusionPolicy())
        XCTAssertEqual(fdCustom.entries.count, 2)
        XCTAssertEqual(
            Set(fdCustom.entries.map(\.id)).count, 2,
            "file and directory rows must not share an ID")
        let plain = CacheScanner().scan(
            instances: [instance], customTargets: targets,
            crashLogPaths: [],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let plainCustom = plain.entries.filter {
            $0.kind == .customFile || $0.kind == .customDirectory
        }
        XCTAssertEqual(plainCustom.count, 2)
        XCTAssertEqual(
            Set(plainCustom.map(\.id)),
            Set(fdCustom.entries.map(\.id)),
            "plain and FD scans mint the same custom IDs")
        let fdReport = await CacheScanner().scanFD(
            appDataLease: lease, instances: [instance],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(
            fdReport.entries.first?.id,
            plain.entries.first {
                $0.kind == .appCacheAndTemp
            }?.id,
            "plain and FD scans mint the same app-cache ID")
        await lease.close()
    }

    /// Gate stage 33: stage 32 canonicalized only the entry-ID
    /// suffix; the native instance ID embeds the container path,
    /// so a /var-spelled FD root still minted a different
    /// instance/entry ID than the plain resolver's canonical
    /// path. Enumeration must canonicalize, and canonicalPath
    /// must fall back lexically when realpath cannot run.
    @MainActor
    func testEnumerationCanonicalPathMatchesPlainRouteIDs()
        async throws
    {
        XCTAssertEqual(
            AppPathSafety.canonicalPath(
                "/var/osmium-nonexistent-xyz/foo"),
            "/private/var/osmium-nonexistent-xyz/foo")
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 7, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        XCTAssertEqual(
            instance.dataContainerPath,
            AppPathSafety.canonicalPath(container.path))
        // Resolver-style instance: canonical path, same identity.
        let plainInstance = AppInstance(
            deviceID: instance.deviceID,
            bundleID: instance.bundleID,
            displayName: instance.displayName,
            origin: instance.origin,
            containerKind: instance.containerKind,
            dataContainerPath: AppPathSafety.canonicalPath(
                container.path),
            dataIdentity: instance.dataIdentity,
            metadataSource: instance.metadataSource)
        XCTAssertEqual(plainInstance.id, instance.id)
        let fdReport = await CacheScanner().scanFD(
            appDataLease: lease, instances: [instance],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let plain = CacheScanner().scan(
            instances: [plainInstance], customTargets: [],
            crashLogPaths: [],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(
            fdReport.entries.first?.id, plain.entries.first?.id)
        await lease.close()
    }

    /// Gate stage 33: plain-path container metadata is another
    /// app's file; an oversized plist must read as identity
    /// unreadable, never load whole into memory.
    func testOversizedContainerMetadataIsUnreadable() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-oversized-meta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let container = root.appendingPathComponent(
            UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(
            at: container, withIntermediateDirectories: true)
        let plist: [String: Any] = [
            "MCMMetadataIdentifier": "com.example.oversized",
            "pad": String(repeating: "x", count: 1_100_000)
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: plist, format: .binary, options: 0)
        let metadataPath = container.appendingPathComponent(
            AppPathSafety.containerMetadataFileName)
        try data.write(to: metadataPath)
        XCTAssertNil(AppPathSafety.readPlistDictionary(
            atPath: metadataPath.path))
        let resolver = InstanceResolver(roots: AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path,
            pluginDataRoot: root.appendingPathComponent("nope-p").path,
            appGroupRoot: root.appendingPathComponent("nope-g").path,
            bundleRoot: root.appendingPathComponent("nope-b").path))
        let resolution = try resolver
            .resolveAllInstancesWithDiagnostics()
        XCTAssertTrue(resolution.instances.isEmpty)
        XCTAssertEqual(resolution.identityUnreadable, 1)
        XCTAssertEqual(resolution.listedApplicationContainers, 1)
    }

    /// Gate stage 33: a case-variant configured custom target
    /// (bundle ID / relative path) is the same APFS target, not
    /// an unmatched target the scan reports completed over, and
    /// it still counts as configured at clean time.
    @MainActor
    func testCustomTargetCaseVariantBundleMatchesAndCleans()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Media", isDirectory: true),
            withIntermediateDirectories: true)
        let blob = container.appendingPathComponent(
            "Library/Media/blob.bin")
        try Data(repeating: 7, count: 4096).write(to: blob)
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID.uppercased(),
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let scanned = await CacheScanner().scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        XCTAssertEqual(scanned.entries.count, 1)
        XCTAssertFalse(scanned.incomplete)
        let plain = CacheScanner().scan(
            instances: [instance], customTargets: [custom],
            crashLogPaths: [],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(
            plain.entries.filter {
                $0.kind == .customDirectory
            }.count, 1)
        let entry = try XCTUnwrap(scanned.entries.first)
        let activeVariant = CacheCustomTarget(
            bundleID: instance.bundleID.uppercased(),
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "library/media", isFile: false,
            autoSelect: true)
        let result = await CacheScanner().cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            activeCustomTargets: [activeVariant])
        XCTAssertEqual(result.cleanedEntryIDs, [entry.id])
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: blob.path))
        await lease.close()
    }

    /// Gate stage 33: a dead root lease leaves every remaining
    /// container unchecked; limitedContainers must count them
    /// all, not one, or intent/merged verdicts understate the
    /// unnamed limited remainder.
    @MainActor
    func testScanFDDeadLeaseCountsEveryUncheckedContainer()
        async throws
    {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let second = AppInstance(
            deviceID: "test", bundleID: "com.example.second",
            displayName: "Second", origin: .native,
            dataContainerPath: root.path + "/" + UUID().uuidString,
            dataIdentity: ContainerFileIdentity(
                device: 1, inode: 2, mode: 0,
                canonicalPath: root.path),
            metadataSource: .containerMetadata)
        await lease.close()
        let report = await CacheScanner().scanFD(
            appDataLease: lease, instances: [instance, second],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertFalse(report.completed)
        XCTAssertEqual(report.checkedContainers, 0)
        XCTAssertEqual(report.limitedContainers, 2)
        XCTAssertTrue(report.entries.isEmpty)
        func custom(for target: AppInstance) -> CacheCustomTarget {
            CacheCustomTarget(
                bundleID: target.bundleID, instanceID: target.id,
                appName: target.displayName,
                containerPath: target.dataContainerPath,
                relativePath: "Library/Media", isFile: false,
                autoSelect: true)
        }
        let customScan = await CacheScanner()
            .scanCustomTargetsFD(
                appDataLease: lease,
                instances: [instance, second],
                customTargets: [custom(for: instance),
                                custom(for: second)],
                exclusions: CacheExclusionPolicy())
        XCTAssertTrue(customScan.incomplete)
        XCTAssertEqual(customScan.limitedCount, 2)
    }

    /// Gate stage 29: capped read bounds the allocation, not
    /// just the stat that preceded it.
    @MainActor
    func testReadCappedBoundsAllocation() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 9, count: 4096).write(
            to: root.appendingPathComponent("blob.bin"))
        let over = try await lease.readCapped(
            "blob.bin", maxBytes: 1024)
        XCTAssertNil(over)
        let exact = try await lease.readCapped(
            "blob.bin", maxBytes: 4096)
        XCTAssertEqual(exact?.count, 4096)
        await lease.close()
    }

    /// Gate stage 30: duplicate-instance dedup keys off the
    /// canonical container, so /var vs /private/var spellings
    /// of one container (same LiveContainer identity) are one
    /// row; exclusion matching is case-insensitive for bundle
    /// IDs and protected prefixes, like the APFS paths and
    /// bundle IDs it guards.
    func testDedupCanonicalSpellingAndExclusionCase() {
        func guest(_ path: String) -> AppInstance {
            AppInstance(
                bundleID: "com.example.guest",
                displayName: "Guest",
                origin: .liveContainer(
                    hostID: "com.example.host",
                    hostDataPath: "/private/var/mobile/Containers/Data/Application/HOST",
                    instanceName: "Guest",
                    instanceUUID: "GUEST-UUID",
                    sharedGroupRoot: nil,
                    isolateAppGroup: false),
                dataContainerPath: path)
        }
        let deduped = CacheScanner.deduplicatedInstances([
            guest("/private/var/mobile/Containers/Data/Application/UUID-1"),
            guest("/var/mobile/Containers/Data/Application/UUID-1/"),
            guest("/private/var/mobile/Containers/Data/Application/UUID-2")
        ])
        XCTAssertEqual(deduped.count, 2)

        let policy = CacheExclusionPolicy(
            excludedBundleIDs: ["com.example.Excluded"],
            protectedPathPrefixes: [
                "/private/var/mobile/Library/Preferences"
            ])
        XCTAssertTrue(policy.isExcluded(
            bundleID: "COM.EXAMPLE.EXCLUDED",
            instanceID: nil, path: nil))
        XCTAssertTrue(policy.isExcluded(
            bundleID: nil, instanceID: nil,
            path: "/var/mobile/Library/preferences/UUID-1"))
        XCTAssertFalse(policy.isExcluded(
            bundleID: "com.example.other",
            instanceID: nil,
            path: "/private/var/mobile/Library/Preferences2/UUID-1"))
        // Reverse direction: purging an ancestor of a protected
        // prefix would delete the protected subtree with it.
        XCTAssertTrue(policy.containsProtectedPath(
            under: "/var/mobile/Library"))
        XCTAssertTrue(policy.containsProtectedPath(
            under: "/private/var/mobile/library/"))
        XCTAssertFalse(policy.containsProtectedPath(
            under: "/private/var/mobile/Library/Preferences"))
        XCTAssertFalse(policy.containsProtectedPath(
            under: "/private/var/mobile/Library/Preferences2"))
        XCTAssertFalse(policy.containsProtectedPath(
            under: "/private/var/mobile/Containers/Data/Application/UUID-1"))
    }

    /// Partial-clean copy counts entries, not records: one entry
    /// with several failures that also appears in a skipped list
    /// is one failed entry (case-folded), and a rescan-only
    /// partial has zero failed entries.
    @MainActor
    func testFailedEntryCountIsUniqueUnion() {
        let result = CacheCleanResult(
            deletedLogicalBytes: 0, deletedAllocatedBytes: 0,
            deletedItemCount: 0, cleanedEntryIDs: ["cleaned"],
            skippedExcludedIDs: ["Excluded-1"],
            skippedInvalidIDs: ["invalid-1", "EXCLUDED-1"],
            failures: [
                CacheCleanFailure(
                    entryID: "invalid-1", path: "/a", reason: "x"),
                CacheCleanFailure(
                    entryID: "invalid-1", path: "/b", reason: "y"),
                CacheCleanFailure(
                    entryID: "Failed-1", path: "/c", reason: "z"),
            ],
            cancelled: false)
        XCTAssertEqual(CleanerViewModel.failedEntryCount(result), 3)
        let rescanOnly = CacheCleanResult(
            deletedLogicalBytes: 1, deletedAllocatedBytes: 1,
            deletedItemCount: 1, cleanedEntryIDs: ["cleaned"],
            skippedExcludedIDs: [], skippedInvalidIDs: [],
            failures: [], cancelled: false)
        XCTAssertEqual(CleanerViewModel.failedEntryCount(rescanOnly), 0)
    }

    /// Gate stage 31: a native instance ID embeds the raw
    /// path spelling, so ID-keyed dedup let /var vs
    /// /private/var (and case-variant) spellings of one
    /// native container double-count; the canonical
    /// container is the key. A group row sharing the app
    /// container's path must not shadow the app row, and a
    /// case-variant spelling of our own bundle is still
    /// our own container.
    func testDedupNativeSpellingGroupShadowAndOwnBundleCase() {
        func native(_ path: String,
                    kind: AppContainerKind = .application)
            -> AppInstance {
            AppInstance(
                bundleID: "com.example.native",
                displayName: "Native",
                origin: .native,
                containerKind: kind,
                dataContainerPath: path)
        }
        let base = "/private/var/mobile/Containers/Data/Application"
        XCTAssertEqual(CacheScanner.deduplicatedInstances([
            native(base + "/UUID-1"),
            native("/var/mobile/Containers/Data/Application/UUID-1"),
            native(base.lowercased() + "/uuid-1")
        ]).count, 1)
        XCTAssertEqual(CacheScanner.deduplicatedInstances([
            native(base + "/UUID-1", kind: .appGroup),
            native(base + "/UUID-1")
        ]).count, 2)
        if let own = Bundle.main.bundleIdentifier {
            XCTAssertTrue(CacheScanner.isOwnBundle(own.uppercased()))
            XCTAssertFalse(CacheScanner.isOwnBundle(
                own + ".other"))
        }
        XCTAssertFalse(CacheScanner.isOwnBundle(nil))
    }

    /// Builds a one-container fixture root and its root lease.
    private func makeFDfixture(
        bundleID: String = "com.example.fdapp"
    ) throws -> (root: URL, container: URL, lease: DirectoryWorkspace) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-fd-\(UUID().uuidString)")
        let container = root.appendingPathComponent(UUID().uuidString)
        for dir in ["Library/Caches", "tmp", "Documents"] {
            try FileManager.default.createDirectory(
                at: container.appendingPathComponent(dir),
                withIntermediateDirectories: true)
        }
        let metadata: [String: Any] = [
            "MCMMetadataIdentifier": bundleID
        ]
        let metadataData = try PropertyListSerialization.data(
            fromPropertyList: metadata, format: .binary, options: 0)
        try metadataData.write(to: container.appendingPathComponent(
            ".com.apple.mobile_container_manager.metadata.plist"))
        let grant = try DirectoryGrant(
            source: .auto, url: root, directory: [])
        let lease = DirectoryWorkspace(
            grant: grant, actions: Set(AccessAction.allCases),
            lifetime: .seconds(600))
        return (root, container, lease)
    }

    /// Regression (Gemini R2): a dup shares the directory seek
    /// offset, so list/scan leaving a descriptor at EOF made the
    /// next scan/clean read nothing and report fake zeros.
    /// list -> scan -> clean -> rescan on the same leases, with
    /// an undeletable residual that must stay measured > 0.
    @MainActor
    func testListScanCleanSameWorkspaceKeepsOffsetAndResidual()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: container
                    .appendingPathComponent("Library/Caches").path)
            try? FileManager.default.removeItem(at: root)
        }
        await lease.scheduleExpiry()
        let caches = container.appendingPathComponent("Library/Caches")
        try Data(repeating: 5, count: 4096).write(
            to: caches.appendingPathComponent("stuck.bin"))
        // Read-only caches dir: purge cannot unlink the residual.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: caches.path)

        _ = try await lease.list()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        XCTAssertGreaterThan(entry.cacheLogicalBytes, 0,
                             "scan after list must not read EOF")

        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty,
                      "undeletable residual is not cleaned")
        XCTAssertGreaterThan(
            result.remainingAllocatedBytesByEntry[entry.id] ?? 0, 0,
            "remaining must measure the residual, not fake zero")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: caches.appendingPathComponent("stuck.bin").path))

        let rescan = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertGreaterThan(
            rescan.entries.first?.cacheLogicalBytes ?? 0, 0,
            "rescan after clean must not read EOF")
        await lease.close()
    }

    @MainActor
    func testOpenRelativeDirectoryRejectsUnsafeComponents() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let rootFD = Darwin.open(root.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(rootFD, 0)
        defer { Darwin.close(rootFD) }
        for bad in [[".."], [""], ["."], ["a/b"], ["/abs"],
                    ["ok", ".."], ["a\0b"]] {
            let fd = HardLinkDeduplicatingWalker
                .openRelativeDirectory(rootFD: rootFD, components: bad)
            XCTAssertEqual(fd, -1, "components \(bad) must be rejected")
            XCTAssertEqual(errno, EINVAL)
        }
        await lease.close()
    }

    @MainActor
    func testWithRootFDEnforcesAction() async throws {
        let (root, _, _) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let grant = try DirectoryGrant(
            source: .auto, url: root, directory: [])
        let readOnly = DirectoryWorkspace(
            grant: grant, actions: [.list, .read],
            lifetime: .seconds(600))
        await readOnly.scheduleExpiry()
        // A read lease must not be usable for deletion.
        do {
            _ = try await readOnly.withRootFD(for: .delete) { $0 }
            XCTFail("delete under a read lease must be denied")
        } catch SystemAccessError.permissionDenied {
            // expected
        }
        // fstat identity alone must not verify list either.
        _ = try await readOnly.rootIdentity()
        let identityCaps = await readOnly.capabilities
        XCTAssertNotEqual(identityCaps[.list], .verified)
        let listed = try await readOnly.withRootFD(for: .list) { $0 >= 0 }
        XCTAssertTrue(listed)
        // Normal return alone does not verify list: a cancelled or
        // incomplete walk returns normally too (Med10).
        var caps = await readOnly.capabilities
        XCTAssertNotEqual(caps[.list], .verified)
        _ = try await readOnly.withRootFD(
            for: .list, capabilityVerified: { $0 }
        ) { $0 >= 0 }
        caps = await readOnly.capabilities
        XCTAssertEqual(caps[.list], .verified)
        await readOnly.close()
    }

    @MainActor
    func testCleanFDWhitelistAndPerTargetFailure() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let caches = container.appendingPathComponent("Library/Caches")
        let tmp = container.appendingPathComponent("tmp")
        let documents = container.appendingPathComponent("Documents")
        try Data(repeating: 1, count: 64).write(
            to: caches.appendingPathComponent("blob.bin"))
        try Data(repeating: 2, count: 64).write(
            to: tmp.appendingPathComponent("scratch.bin"))
        try Data(repeating: 3, count: 64).write(
            to: documents.appendingPathComponent("keep.bin"))

        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots,
            displayNames: ["com.example.fdapp": "FD App"])
        XCTAssertEqual(enumeration.instances.first?.displayName, "FD App")
        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        // Forge an entry whose Caches snapshot identity is unknown
        // and which also names Documents: Documents must be
        // refused untouched, Caches must fail, and tmp must still
        // clean (one target failing never skips the other).
        var snapshots = entry.targetSnapshots.map { snap in
            snap.relativePath == "Library/Caches"
                ? CacheTargetSnapshot(
                    path: snap.path, relativePath: snap.relativePath,
                    existed: true, identityKnown: false,
                    device: 0, inode: 0, fileTypeMode: 0)
                : snap
        }
        snapshots.append(CacheTargetSnapshot(
            path: documents.path, relativePath: "Documents",
            existed: true, identityKnown: true,
            device: entry.containerIdentity?.device ?? 0,
            inode: 1, fileTypeMode: 0))
        let forged = CacheScanEntry(
            id: entry.id, kind: entry.kind,
            instanceID: entry.instanceID, bundleID: entry.bundleID,
            displayName: entry.displayName,
            containerPath: entry.containerPath,
            containerIdentity: entry.containerIdentity,
            targetSnapshots: snapshots,
            cacheLogicalBytes: entry.cacheLogicalBytes,
            cacheAllocatedBytes: entry.cacheAllocatedBytes,
            tempLogicalBytes: entry.tempLogicalBytes,
            tempAllocatedBytes: entry.tempAllocatedBytes,
            cacheKnown: entry.cacheKnown, tempKnown: entry.tempKnown,
            limited: false, excluded: false,
            selectedByDefault: true)
        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [forged],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: documents.appendingPathComponent("keep.bin").path),
            "Documents is never a cleanable target")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: caches.appendingPathComponent("blob.bin").path),
            "unknown-identity target must not be purged")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: tmp.appendingPathComponent("scratch.bin").path),
            "tmp still cleans when Caches fails")
        await lease.close()
    }

    @MainActor
    func testCleanFDCancelledCrashLogsIsNotSkippedInvalid() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let crashEntry = CacheScanEntry(
            id: "crash-logs", kind: .crashLogs, instanceID: nil,
            bundleID: nil, displayName: "Crash Logs",
            containerPath: AppCrashLogLocation.directoryPath,
            containerIdentity: ContainerFileIdentity(
                device: 1, inode: 2, mode: 0,
                canonicalPath: AppCrashLogLocation.directoryPath),
            targetSnapshots: [CacheTargetSnapshot(
                path: AppCrashLogLocation.directoryPath,
                relativePath: nil, existed: true,
                identityKnown: true, device: 1, inode: 2,
                fileTypeMode: 0)],
            cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
            tempLogicalBytes: 0, tempAllocatedBytes: 0,
            cacheKnown: true, tempKnown: true,
            limited: false, excluded: false,
            selectedByDefault: true)
        let token = AppCancellationToken()
        token.cancel()
        let scanner = CacheScanner()
        let result = await scanner.cleanFD(
            appDataLease: lease, crashLogLease: lease,
            entries: [crashEntry],
            exclusions: CacheExclusionPolicy(),
            cancellation: token)
        XCTAssertTrue(result.cancelled)
        XCTAssertTrue(result.skippedInvalidIDs.isEmpty)
        XCTAssertTrue(result.failures.isEmpty)
        await lease.close()
    }

    @MainActor
    func testCustomTargetFDScanAndClean() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let customDir = container.appendingPathComponent("Library/Media")
        try FileManager.default.createDirectory(
            at: customDir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 128).write(
            to: customDir.appendingPathComponent("clip.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let scanner = CacheScanner()
        let scanned = await scanner.scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        let entry = try XCTUnwrap(scanned.entries.first)
        XCTAssertFalse(entry.limited)
        XCTAssertTrue(entry.selectedByDefault)
        XCTAssertGreaterThan(entry.cacheLogicalBytes, 0)
        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            activeCustomTargets: [custom])
        XCTAssertEqual(result.cleanedEntryIDs, [entry.id])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: customDir.appendingPathComponent("clip.bin").path))
        await lease.close()
    }

    /// Gate stage 1: a dead root lease mid-custom-scan stops the
    /// walk with targets unchecked; that partial result must be
    /// flagged incomplete so the merged report never reads
    /// completed (and never replays from the scan cache).
    @MainActor
    func testCustomScanFDDeadLeaseIsIncomplete() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        await lease.close()
        let scanned = await CacheScanner().scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        XCTAssertTrue(scanned.incomplete)
        XCTAssertFalse(scanned.cancelled)
        XCTAssertTrue(scanned.entries.isEmpty)
        XCTAssertEqual(scanned.limitedCount, 1)
    }

    /// Gate stage 4 (L1): an unknown (.directoryName)
    /// container with a custom target whose lease dies
    /// during the custom scan is one hidden container in
    /// the intent count, not two. scanFD (which the
    /// service always runs first over the same instances)
    /// already counted it — as a limited row when the
    /// lease died after the app scan, or in its dead-lease
    /// remainder when it died before — so the custom
    /// dead-lease remainder must not count it again; with
    /// no custom row in entries, hiddenLimitedCount could
    /// not back a duplicate out. The custom scan still
    /// reports incomplete, never completed.
    @MainActor
    func testCustomDeadLeaseUnknownCountedOnceIntent()
        async throws
    {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let orphanName = UUID().uuidString
        let orphan = root.appendingPathComponent(orphanName)
        for dir in ["Library/Caches", "tmp", "Library/Media"] {
            try FileManager.default.createDirectory(
                at: orphan.appendingPathComponent(dir),
                withIntermediateDirectories: true)
        }
        let unknown = AppInstance(
            deviceID: "test",
            bundleID: orphanName.lowercased(),
            displayName: orphanName.lowercased(),
            origin: .native,
            dataContainerPath: orphan.path,
            metadataSource: .directoryName)
        let custom = CacheCustomTarget(
            bundleID: unknown.bundleID, instanceID: unknown.id,
            appName: unknown.displayName,
            containerPath: unknown.dataContainerPath,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let scanner = CacheScanner()
        func mergedHidden(
            _ app: CacheScanReport,
            _ customScan: CacheScanner.CustomScanFDResult
        ) -> Int {
            AppToolboxIntentBackend.hiddenLimitedCount(
                in: CacheScanReport(
                    entries: app.entries + customScan.entries,
                    checkedContainers: app.checkedContainers,
                    limitedContainers: app.limitedContainers
                        + customScan.limitedCount,
                    excludedCount: app.excludedCount,
                    totalReclaimableLogicalBytes: 0,
                    totalReclaimableAllocatedBytes: 0,
                    completed: false, cancelled: false))
        }
        // Lease alive for the app scan (unknown row counted
        // once), dead for the custom scan.
        let appReport = await scanner.scanFD(
            appDataLease: lease, instances: [unknown],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(appReport.limitedContainers, 1)
        XCTAssertEqual(appReport.entries.count, 1)
        XCTAssertFalse(appReport.completed)
        await lease.close()
        let customAfterRow = await scanner.scanCustomTargetsFD(
            appDataLease: lease, instances: [unknown],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        XCTAssertTrue(customAfterRow.incomplete)
        XCTAssertTrue(customAfterRow.entries.isEmpty)
        XCTAssertEqual(customAfterRow.limitedCount, 0)
        XCTAssertEqual(
            mergedHidden(appReport, customAfterRow), 1,
            "app row + dead-lease custom remainder is one container")
        // Lease already dead for the app scan: its remainder
        // counts the unknown container, custom adds nothing.
        let deadAppReport = await scanner.scanFD(
            appDataLease: lease, instances: [unknown],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        XCTAssertEqual(deadAppReport.limitedContainers, 1)
        XCTAssertTrue(deadAppReport.entries.isEmpty)
        XCTAssertFalse(deadAppReport.completed)
        let customAfterRemainder = await scanner
            .scanCustomTargetsFD(
                appDataLease: lease, instances: [unknown],
                customTargets: [custom],
                exclusions: CacheExclusionPolicy())
        XCTAssertTrue(customAfterRemainder.incomplete)
        XCTAssertEqual(customAfterRemainder.limitedCount, 0)
        XCTAssertEqual(
            mergedHidden(deadAppReport, customAfterRemainder), 1,
            "app remainder + custom remainder is one container")
    }

    @MainActor
    func testMeasureTreeFDWideTree() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-wide-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for i in 0..<200 {
            let dir = root.appendingPathComponent("sib\(i)")
            try FileManager.default.createDirectory(
                at: dir, withIntermediateDirectories: true)
            try Data(repeating: 1, count: 32).write(
                to: dir.appendingPathComponent("f.bin"))
        }
        let fd = Darwin.open(root.path, O_RDONLY | O_DIRECTORY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        var seen = Set<FileIdentityKey>()
        let measure = HardLinkDeduplicatingWalker.measureTreeFD(
            rootFD: fd, displayPath: root.path,
            seenIdentities: &seen)
        XCTAssertEqual(measure.fileCount, 200)
        XCTAssertEqual(measure.inaccessibleCount, 0)
        XCTAssertFalse(measure.cancelled)
    }
    /// Service routing: custom targets merge with the FD built-in
    /// scan instead of forcing the plain-path scanner, and a
    /// cancelled clean returns its result with a cancelled rescan
    /// instead of throwing the result away.
    @MainActor
    func testServiceMergesCustomTargetsAndSkipsRescanAfterCancel()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 64).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let customDir = container.appendingPathComponent("Library/Media")
        try FileManager.default.createDirectory(
            at: customDir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 128).write(
            to: customDir.appendingPathComponent("clip.bin"))

        let support = root.appendingPathComponent("Support")
        let paths = StoragePaths(rootDirectory: support)
        try paths.ensureDirectoriesExist()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let provider = FixtureAppRootAccessProvider(
            roots: roots, appDataLease: lease)
        let service = AppToolboxService(
            paths: paths,
            blobStore: JSONBlobStore(paths: paths),
            versionStore: JSONVersionStore(paths: paths),
            journalStore: JSONJournalStore(paths: paths),
            coordinator: TaskCoordinator(
                taskStore: JSONTaskStore(paths: paths)),
            rootAccessProvider: provider)
        let session = try await service.makeAuthorizedSession()
        let custom = CacheCustomTarget(
            bundleID: "com.example.fdapp", appName: "FD App",
            containerPath: container.path,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let outcome = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(customTargets: [custom]))
        XCTAssertTrue(outcome.report.entries.contains {
            $0.kind == .appCacheAndTemp
        }, "built-in entry must survive custom targets")
        XCTAssertTrue(outcome.report.entries.contains {
            $0.kind == .customDirectory
        }, "custom entry must merge into the FD scan")

        let token = AppCancellationToken()
        token.cancel()
        let cleaned = try await service.cleanCaches(
            session: session,
            request: AppCacheCleanRequest(
                entries: outcome.report.entries,
                customTargets: [custom],
                scannedAt: outcome.report.scannedAt),
            rescan: AppCacheScanRequest(customTargets: [custom]),
            cancellation: token)
        XCTAssertTrue(cleaned.result.cancelled)
        XCTAssertTrue(cleaned.rescan.cancelled)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: customDir.appendingPathComponent("clip.bin").path))
        await lease.close()
    }

    private func makeFDService(
        root: URL, provider: FixtureAppRootAccessProvider
    ) throws -> AppToolboxService {
        let paths = StoragePaths(
            rootDirectory: root.appendingPathComponent("Support"))
        try paths.ensureDirectoriesExist()
        return AppToolboxService(
            paths: paths,
            blobStore: JSONBlobStore(paths: paths),
            versionStore: JSONVersionStore(paths: paths),
            journalStore: JSONJournalStore(paths: paths),
            coordinator: TaskCoordinator(
                taskStore: JSONTaskStore(paths: paths)),
            rootAccessProvider: provider)
    }

    /// Stage 12: a rescan that throws (lease died during the
    /// clean) must not discard the clean result — same rule as
    /// the cancelled rescan — and must not read fully cleaned.
    @MainActor
    func testCleanCachesRescanFailureKeepsResult() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 64).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            appDataLease: lease)
        let service = try makeFDService(root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()
        let scan = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertFalse(scan.report.entries.isEmpty)

        await lease.close()
        let cleaned = try await service.cleanCaches(
            session: session,
            request: AppCacheCleanRequest(
                entries: scan.report.entries,
                scannedAt: scan.report.scannedAt),
            rescan: AppCacheScanRequest())
        XCTAssertTrue(cleaned.rescanFailed)
        XCTAssertFalse(cleaned.rescan.completed)
        XCTAssertFalse(cleaned.rescan.cancelled)
        XCTAssertFalse(cleaned.isFullyCleaned)
        XCTAssertFalse(cleaned.result.failures.isEmpty,
                       "clean outcome must survive the failed rescan")
        XCTAssertFalse(cleaned.rescan.notes.isEmpty)
    }

    /// Grok High1 (FD): crash logs requested but no crash lease
    /// granted must not report a completed scan (which the
    /// 5-minute cache would replay as "checked, empty"); the
    /// grant's reason lands in the notes.
    @MainActor
    func testScanCachesCrashLogsNoLeaseIsIncompleteFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 64).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            crashLogUnavailableReason: "fixture crash denied",
            appDataLease: lease)
        let service = try makeFDService(root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()

        let outcome = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(includeCrashLogs: true))
        XCTAssertFalse(outcome.report.completed,
                       "unscanned crash logs are not a completed scan")
        XCTAssertFalse(outcome.report.cancelled)
        XCTAssertTrue(outcome.report.notes.contains {
            $0.contains("fixture crash denied")
        }, "notes must carry the reason: \(outcome.report.notes)")
        XCTAssertFalse(outcome.report.entries.contains {
            $0.kind == .crashLogs
        })

        // Control: without the crash-log request the same scan
        // completes.
        let control = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertTrue(control.report.completed)
        await lease.close()
    }

    /// Stage 23: an identity-unreadable container is a limited
    /// container with no entry row, and it may belong to any
    /// bundle. The intent clean must therefore neither call an
    /// unknown bundle not-found nor report a known bundle fully
    /// cleaned while such a container exists; the known cache
    /// still cleans and the verdict is partial with freed bytes.
    @MainActor
    func testIntentCleanAppWithIdentityUnreadableContainerIsPartial()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let blob = container.appendingPathComponent(
            "Library/Caches/blob.bin")
        try Data(repeating: 1, count: 4096).write(to: blob)
        // Orphan UUID container: listed, identity unreadable.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(UUID().uuidString),
            withIntermediateDirectories: true)
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            appDataLease: lease)
        let service = try makeFDService(root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()
        let scan = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertEqual(scan.report.limitedContainers, 1,
                       "identity-unreadable container counts limited")
        // 0.3.7 FD: the orphan gets a limited unknown row
        // (identityVerified false); the known row is clean.
        XCTAssertTrue(scan.report.entries.contains {
            $0.limited && !$0.identityVerified
        }, "orphan row is limited + identity-unverified")
        XCTAssertTrue(scan.report.entries.contains {
            !$0.limited && $0.identityVerified
                && $0.bundleID == "com.example.fdapp"
        })
        XCTAssertFalse(scan.report.completed)

        let backend = AppToolboxIntentBackend(service: service)
        do {
            _ = try await backend.cleanAppCaches(
                bundleID: "com.example.missing")
            XCTFail("unknown bundle must not succeed")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("hidden container: partial, not \(error)")
                return
            }
        }
        do {
            _ = try await backend.cleanAppCaches(
                bundleID: "com.example.fdapp")
            XCTFail("hidden container must not read fully cleaned")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("expected partial, got \(error)")
                return
            }
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: blob.path),
                       "known cache still cleans before the partial verdict")
        await lease.close()
    }

    /// Gate stage 34: the FD enumeration walks native
    /// containers only, so a LiveContainer host's guests went
    /// unchecked while the report read completed — an intent
    /// clean called a guest-only bundle not-found and clean-all
    /// reported success over guest caches. A full scan over a
    /// host is incomplete with one unnamed limited container;
    /// a scoped rescan naming its containers is not polluted.
    @MainActor
    func testLiveContainerGuestsUncheckedIsIncompleteFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture(
            bundleID: "com.example.LiveContainer")
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let guestCaches = container.appendingPathComponent(
            "Documents/Data/Application/\(UUID().uuidString)"
                + "/Library/Caches")
        try FileManager.default.createDirectory(
            at: guestCaches, withIntermediateDirectories: true)
        let guestBlob = guestCaches
            .appendingPathComponent("guest.bin")
        try Data(repeating: 2, count: 4096).write(to: guestBlob)
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            appDataLease: lease)
        let service = try makeFDService(
            root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()
        let scan = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertFalse(scan.report.completed,
                       "guests unchecked is not a completed scan")
        XCTAssertEqual(scan.report.limitedContainers, 1,
                       "one unnamed limited remainder for guests")
        XCTAssertTrue(scan.report.entries.allSatisfy { !$0.limited })
        XCTAssertTrue(scan.report.notes.contains {
            $0.contains("LiveContainer")
        }, "notes must name the gap: \(scan.report.notes)")
        // Scoped rescan: named containers only, no pollution.
        let host = try XCTUnwrap(scan.instances.first)
        let scoped = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [host.id]))
        XCTAssertTrue(scoped.report.completed)
        XCTAssertEqual(scoped.report.limitedContainers, 0)

        let backend = AppToolboxIntentBackend(service: service)
        do {
            _ = try await backend.cleanAppCaches(
                bundleID: "com.example.guestonly")
            XCTFail("guest-only bundle must not succeed")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("guests unchecked: partial, not \(error)")
                return
            }
        }
        do {
            _ = try await backend.cleanAllAppCaches()
            XCTFail("clean-all must not read fully cleaned")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("expected partial, got \(error)")
                return
            }
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: guestBlob.path),
            "guest cache was never claimed cleaned")
        await lease.close()
    }

    /// Gate stage 35: plain-route mirror of stage 34 — a guest
    /// whose LCContainerInfo.plist is present but invalid was
    /// silently skipped and the plain scan read completed over
    /// its cache. Full scan is incomplete with an unnamed
    /// limited remainder; a scoped rescan is not polluted.
    @MainActor
    func testUnreadableLiveContainerGuestIsIncompletePlain()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "GuestUnreadable",
            bundleID: "com.example.LiveContainer")
        defer { harness.cleanup() }
        let guest = harness.containerURL.appendingPathComponent(
            "Documents/Data/Application/\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: guest.appendingPathComponent(
                "Library/Caches", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(
            to: guest.appendingPathComponent(
                "LCContainerInfo.plist"))
        try Data(repeating: 3, count: 4096).write(
            to: guest.appendingPathComponent(
                "Library/Caches/guest.bin"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let scan = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertFalse(scan.report.completed,
                       "unreadable guest is not a completed scan")
        XCTAssertGreaterThanOrEqual(
            scan.report.limitedContainers, 1)
        XCTAssertTrue(scan.report.notes.contains {
            $0.contains("LiveContainer")
        }, "notes must name the gap: \(scan.report.notes)")
        let host = try XCTUnwrap(scan.instances.first)
        let scoped = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [host.id]))
        XCTAssertTrue(scoped.report.completed)
        XCTAssertEqual(scoped.report.limitedContainers, 0)
    }

    /// Gate stage 36: a guest root that is a symlink to an
    /// unlistable directory was read as proven-no-guests
    /// (lstat success, not a directory), so the plain scan
    /// completed over guests nobody could check.
    @MainActor
    func testSymlinkedUnreadableGuestRootIsIncompletePlain()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "GuestRootSymlink",
            bundleID: "com.example.LiveContainer")
        let locked = harness.root.appendingPathComponent(
            "locked-guests", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: locked.path)
            harness.cleanup()
        }
        try FileManager.default.createDirectory(
            at: locked, withIntermediateDirectories: true)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: locked.path)
        let dataDir = harness.containerURL
            .appendingPathComponent("Documents/Data",
                                    isDirectory: true)
        try FileManager.default.createDirectory(
            at: dataDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: dataDir.appendingPathComponent("Application"),
            withDestinationURL: locked)
        let session = try await harness.service
            .makeAuthorizedSession()
        let scan = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertFalse(scan.report.completed,
                       "unlistable symlinked guest root is not a completed scan")
        XCTAssertGreaterThanOrEqual(
            scan.report.limitedContainers, 1)
        XCTAssertTrue(scan.report.notes.contains {
            $0.contains("LiveContainer")
        }, "notes must name the gap: \(scan.report.notes)")
    }

    /// Gate stage 35: a pre-cancelled token over an empty
    /// instance/entry set never enters the loops that set
    /// `cancelled`, and read completed/uncancelled — a
    /// cacheable fake zero. Both routes seed from the token.
    @MainActor
    func testPreCancelledEmptyScanAndCleanAreCancelled()
        async throws
    {
        let token = AppCancellationToken()
        token.cancel()
        let plain = CacheScanner().scan(
            instances: [], customTargets: [], crashLogPaths: [],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0, cancellation: token)
        XCTAssertTrue(plain.cancelled)
        XCTAssertFalse(plain.completed)
        let plainClean = CacheScanner().clean(
            entries: [], cancellation: token)
        XCTAssertTrue(plainClean.cancelled)
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let fd = await CacheScanner().scanFD(
            appDataLease: lease, instances: [],
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0, cancellation: token)
        XCTAssertTrue(fd.cancelled)
        XCTAssertFalse(fd.completed)
        let fdClean = await CacheScanner().cleanFD(
            appDataLease: lease, entries: [],
            exclusions: CacheExclusionPolicy(),
            cancellation: token)
        XCTAssertTrue(fdClean.cancelled)
        await lease.close()
    }

    /// Grok High1 (plain path): no lease and no crash-log paths
    /// is likewise incomplete, with the reason noted.
    @MainActor
    func testScanCachesCrashLogsNoLeaseOrPathsIsIncompletePlain()
        async throws
    {
        let harness = try AppToolboxHarness(name: "CrashUnscanned")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let outcome = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(includeCrashLogs: true))
        XCTAssertFalse(outcome.report.completed)
        XCTAssertFalse(outcome.report.notes.isEmpty,
                       "unscanned crash logs must be noted")
        XCTAssertFalse(outcome.report.entries.contains {
            $0.kind == .crashLogs
        })
    }

    /// Grok Med3 (FD): a file modified after the scan is kept,
    /// and its entry is not counted cleaned; the kept item is
    /// recorded as a failure.
    @MainActor
    func testCleanFDSkippedNewerItemIsNotCleaned() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let blob = container.appendingPathComponent(
            "Library/Caches/blob.bin")
        try Data(repeating: 1, count: 64).write(to: blob)
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        // Modified after the scan started: not what was reviewed.
        try Data(repeating: 2, count: 64).write(to: blob)

        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty,
                      "kept newer item means not cleaned")
        XCTAssertTrue(result.failures.contains {
            $0.entryID == entry.id
                && $0.reason.contains("modified after the scan")
        }, "kept item must be recorded: \(result.failures)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
        await lease.close()
    }

    /// Grok Med3 (crash logs FD): same rule on the crash purge.
    @MainActor
    func testCleanCrashLogsFDSkippedNewerItemIsNotCleaned()
        async throws
    {
        let crashDir = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: crashDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: crashDir) }
        let crashFile = crashDir.appendingPathComponent("a.crash")
        try Data(repeating: 3, count: 128).write(to: crashFile)
        let grant = try DirectoryGrant(
            source: .auto, url: crashDir, directory: [])
        let lease = DirectoryWorkspace(
            grant: grant, actions: Set(AccessAction.allCases),
            lifetime: .seconds(600))
        await lease.scheduleExpiry()
        let outcome = await CacheScanner.crashLogEntryFD(
            lease: lease, isLeaf: true)
        let entry = try XCTUnwrap(outcome.entry)
        let scannedAt = Date()
        try Data(repeating: 4, count: 128).write(to: crashFile)

        let result = await CacheScanner().cleanFD(
            appDataLease: nil, crashLogLease: lease,
            crashLogLeaseIsLeaf: true, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            scannedAt: scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertTrue(result.failures.contains {
            $0.entryID == entry.id
                && $0.reason.contains("modified after the scan")
        }, "kept crash log must be recorded: \(result.failures)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: crashFile.path))
        await lease.close()
    }

    /// Grok Med3 (plain path): same rule through the service.
    @MainActor
    func testPlainCleanSkippedNewerItemIsNotCleaned() async throws {
        let harness = try AppToolboxHarness(name: "PlainNewer")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        let entry = try XCTUnwrap(scanned.report.entries.first {
            $0.kind == .appCacheAndTemp
        })
        XCTAssertFalse(entry.limited)
        let blob = harness.containerURL.appendingPathComponent(
            "Library/Caches/blob.bin")
        try Data("rewritten-after-scan".utf8).write(to: blob)

        let cleaned = try await harness.service.cleanCaches(
            session: session,
            request: AppCacheCleanRequest(
                entries: [entry],
                scannedAt: scanned.report.scannedAt),
            rescan: AppCacheScanRequest())
        XCTAssertTrue(cleaned.result.cleanedEntryIDs.isEmpty)
        XCTAssertTrue(cleaned.result.failures.contains {
            $0.entryID == entry.id
                && $0.reason.contains("modified after the scan")
        }, "kept item must be recorded: \(cleaned.result.failures)")
        XCTAssertFalse(cleaned.isFullyCleaned)
        XCTAssertTrue(FileManager.default.fileExists(atPath: blob.path))
    }

    /// Grok R2 Low8: hardlinked bytes are freed only when the
    /// last link is deleted. One link inside the purge plus one
    /// outside frees 0; both links inside frees the size once.
    func testPurgeHardlinkBytesCountedOnlyOnLastLink() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-hardlink-\(UUID().uuidString)")
        let purgeDir = root.appendingPathComponent("purge", isDirectory: true)
        try FileManager.default.createDirectory(
            at: purgeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let inside = purgeDir.appendingPathComponent("blob.bin")
        let outside = root.appendingPathComponent("outside.bin")
        try Data(repeating: 7, count: 4096).write(to: inside)
        try FileManager.default.linkItem(at: inside, to: outside)

        let first = try SafeTreeOperations.purgeDirectoryContents(
            at: purgeDir.path)
        XCTAssertEqual(first.deletedItems, 1)
        XCTAssertEqual(first.deletedLogicalBytes, 0,
                       "outside link remains: nothing freed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))

        // Both links inside: counted exactly once.
        let a = purgeDir.appendingPathComponent("a.bin")
        let b = purgeDir.appendingPathComponent("b.bin")
        try Data(repeating: 8, count: 4096).write(to: a)
        try FileManager.default.linkItem(at: a, to: b)
        let second = try SafeTreeOperations.purgeDirectoryContents(
            at: purgeDir.path)
        XCTAssertEqual(second.deletedItems, 2)
        XCTAssertEqual(second.deletedLogicalBytes, 4096)
    }

    /// Gate stage 37: protected purge names compare
    /// case-folded — APFS is case-insensitive, so a
    /// case-variant container-metadata name is the same
    /// protected file and must survive the purge.
    func testPurgeProtectsCaseVariantMetadataName() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-protected-case-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let variant = root.appendingPathComponent(
            ".COM.APPLE.MOBILE_CONTAINER_MANAGER.METADATA.PLIST")
        try Data("metadata".utf8).write(to: variant)
        try Data("blob".utf8).write(
            to: root.appendingPathComponent("blob.bin"))
        let outcome = try SafeTreeOperations
            .purgeDirectoryContents(at: root.path)
        XCTAssertEqual(outcome.deletedItems, 1)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: variant.path),
            "case-variant metadata must be protected")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("blob.bin").path))
    }

    /// Gate stage 37: resolveInstances matches bundle IDs
    /// case-insensitively (stage 30/31 rule) and carries the
    /// on-disk spelling, instead of reporting a case-variant
    /// request as not installed.
    @MainActor
    func testResolveInstancesCaseVariantBundleID() async throws {
        let harness = try AppToolboxHarness(
            name: "ResolveCaseVariant",
            bundleID: "com.example.FixtureApp")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let found = try session.resolver.resolveInstances(
            forBundleID: "COM.EXAMPLE.FIXTUREAPP")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.bundleID,
                       "com.example.FixtureApp")
        XCTAssertNotNil(found.first?.dataIdentity)
    }

    /// Gate stage 38: group IDs compare case-folded like
    /// bundle IDs — "GROUP.…" is the same group for intent
    /// lookup, groupRelation and backup parts, not an app.
    func testGroupIDCaseVariant() {
        XCTAssertTrue(AppPathSafety.isGroupID("GROUP.com.example.App"))
        XCTAssertEqual(
            AppPathSafety.backupParts(for: "GROUP.com.example.App"),
            ["Group"])
        XCTAssertEqual(
            AppPathSafety.groupRelation(
                groupID: "GROUP.com.example.App",
                bundleID: "com.example.app"), 2)
    }

    /// Gate stage 38: resolveInstances finds a group by a
    /// case-variant request (and requestedGroups likewise),
    /// keyed by the on-disk spelling with a real identity.
    @MainActor
    func testResolveInstancesCaseVariantGroupID() async throws {
        let harness = try AppToolboxHarness(
            name: "ResolveGroupCaseVariant",
            bundleID: "com.example.FixtureApp")
        defer { harness.cleanup() }
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP-0001",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.FixtureApp", at: groupURL)
        let session = try await harness.service
            .makeAuthorizedSession()
        let found = try session.resolver.resolveInstances(
            forBundleID: "GROUP.COM.EXAMPLE.FIXTUREAPP")
        XCTAssertEqual(found.count, 1)
        XCTAssertEqual(found.first?.bundleID,
                       "group.com.example.FixtureApp")
        XCTAssertTrue(found.first?.isGroupContainer == true)
        XCTAssertNotNil(found.first?.dataIdentity)
        let app = try session.resolver.resolveInstances(
            forBundleID: "com.example.FixtureApp",
            requestedGroups: ["GROUP.COM.EXAMPLE.FIXTUREAPP"])
        XCTAssertEqual(
            app.first?.appGroupPaths.keys.sorted(),
            ["group.com.example.FixtureApp"])
    }

    /// Gate stage 38: the Cleaner exclusion toggle reads and
    /// removes case-variant spellings, matching the scan
    /// exclusion policy instead of stacking a second spelling.
    @MainActor
    func testCleanerExclusionToggleCaseVariant() throws {
        let harness = try AppToolboxHarness(
            name: "ExclusionToggleCase")
        defer { harness.cleanup() }
        let model = CleanerViewModel(service: harness.service)
        model.draft.excludedBundleIDs = ["COM.EXAMPLE.FIXTURE"]
        XCTAssertTrue(model.isBundleExcluded("com.example.fixture"))
        model.toggleExcludedBundle("com.example.fixture")
        XCTAssertTrue(model.draft.excludedBundleIDs.isEmpty)
        model.toggleExcludedBundle("com.example.fixture")
        XCTAssertEqual(model.draft.excludedBundleIDs,
                       ["com.example.fixture"])
    }

    /// Gate stage 38: clearBadge matches a case-variant
    /// Shortcuts identifier and writes under the stored
    /// spelling, not a phantom exact-key row.
    func testClearBadgeCaseVariantIdentifier() async throws {
        final class FakeBadges: BadgeRepositoryProtocol, @unchecked Sendable {
            var writtenFor: String?
            func loadBadges(
                displayNameMap: [String: String]
            ) async throws -> [AppBadgeItem] {
                [AppBadgeItem(
                    bundleID: "com.example.App",
                    displayName: "App", badge: "3")]
            }
            func setBadge(
                _ value: String, for bundleID: String
            ) async throws -> BadgeWriteResult {
                writtenFor = bundleID
                return BadgeWriteResult(receipt: nil)
            }
            func clearAllBadges() async throws -> BadgeWriteResult {
                BadgeWriteResult(receipt: nil)
            }
            func loadBackupSnapshot() async throws
                -> BadgeBackupSnapshot? { nil }
            func restoreBackup() async throws -> BadgeWriteResult {
                BadgeWriteResult(receipt: nil)
            }
        }
        let fake = FakeBadges()
        let backend = BadgeRepositoryIntentBackend(repository: fake)
        try await backend.clearBadge(for: "COM.EXAMPLE.APP")
        XCTAssertEqual(fake.writtenFor, "com.example.App")
    }

    /// Gate stage 39: a native manifest recorded under a
    /// case-variant spelling validates for the same app
    /// (stage 38 fixed descriptor/target, not the manifest
    /// re-validation backup history and safety checks use).
    @MainActor
    func testManifestValidationCaseVariantBundleID() throws {
        let harness = try AppToolboxHarness(
            name: "ManifestCaseVariant")
        defer { harness.cleanup() }
        let backup = try harness.makeNativeBackupDirectory()
        let manifest = try BackupImporter()
            .loadAndValidateNativeManifest(
                at: backup,
                expectedBundleID: "COM.EXAMPLE.FIXTURE")
        XCTAssertEqual(manifest.bundleID, harness.bundleID)
        XCTAssertThrowsError(
            try BackupImporter().loadAndValidateNativeManifest(
                at: backup,
                expectedBundleID: "com.example.other"))
    }

    /// Gate stage 39: validateInstance must not pin a
    /// replacement against a missing identity — no carried
    /// identity is not a verified identity (stage 29).
    @MainActor
    func testValidateInstanceNilIdentityThrows() async throws {
        let harness = try AppToolboxHarness(
            name: "ValidateNilIdentity")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        defer {
            Task { await harness.service.releaseSession(session) }
        }
        let unidentified = AppInstance(
            bundleID: harness.bundleID,
            displayName: "Fixture",
            origin: .native,
            dataContainerPath: harness.containerURL.path,
            dataIdentity: nil)
        XCTAssertThrowsError(
            try session.resolver.validateInstance(unidentified))
    }

    /// Gate stage 39: catalog completeness reflects
    /// enumeration, and hasBackup matches the isolated
    /// backup directory a real backup actually creates.
    @MainActor
    func testCatalogCompleteAndHasBackupAfterBackup()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "CatalogHasBackup")
        defer { harness.cleanup() }
        let backend = AppToolboxIntentBackend(
            service: harness.service)
        _ = try await backend.backupApp(
            bundleID: harness.bundleID)
        let session = try await harness.service
            .makeAuthorizedSession()
        let snapshot = try await harness.service.loadCatalog(
            session: session, discover: true,
            includeGroups: true, force: true)
        await harness.service.releaseSession(session)
        XCTAssertTrue(snapshot.complete)
        let entry = try XCTUnwrap(snapshot.entries.first {
            $0.instance.bundleID == harness.bundleID
        })
        XCTAssertTrue(entry.hasBackup)
    }

    /// Gate stage 39: with an identity-unreadable container
    /// in the root, Shortcuts backup/list must report
    /// partial — neither a pick-one success nor not-found —
    /// because the unchecked container may be this bundle
    /// or a second container for it.
    @MainActor
    func testIntentBackupPartialWhenCatalogIncomplete()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "IntentBackupPartial")
        defer { harness.cleanup() }
        try FileManager.default.createDirectory(
            at: harness.applicationDataRoot
                .appendingPathComponent(UUID().uuidString),
            withIntermediateDirectories: true)
        let backend = AppToolboxIntentBackend(
            service: harness.service)
        do {
            _ = try await backend.backupApp(
                bundleID: harness.bundleID)
            XCTFail("Partial catalog must not pick one")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                return XCTFail("Expected partial, got \(error)")
            }
        }
        do {
            _ = try await backend.listBackups(
                identifier: "com.example.missing")
            XCTFail("Partial catalog must not prove absence")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                return XCTFail("Expected partial, got \(error)")
            }
        }
    }

    /// Gate stage 40: a root that cannot be listed at all is
    /// unchecked, not empty — enumeration diagnostics must
    /// count it, or the catalog/plain scan reads complete
    /// over a root nobody enumerated.
    func testRootUnlistableCountsIdentityUnreadable() throws {
        let harness = try AppToolboxHarness(
            name: "RootUnlistable")
        defer { harness.cleanup() }
        let resolver = InstanceResolver(
            roots: AppContainerRoots(
                deviceID: "fixture",
                applicationDataRoot:
                    harness.applicationDataRoot.path,
                pluginDataRoot: harness.root
                    .appendingPathComponent("nope-plugin").path,
                appGroupRoot: harness.root
                    .appendingPathComponent("nope-group").path,
                bundleRoot: harness.root
                    .appendingPathComponent("nope-bundle").path,
                launchServicesStorePath: nil),
            access: DenyingContainerAccess())
        let discovery = try resolver
            .resolveAllInstancesWithDiagnostics()
        XCTAssertTrue(discovery.instances.isEmpty)
        XCTAssertGreaterThan(discovery.identityUnreadable, 0)
    }

    /// Gate stage 40: two group containers claiming one
    /// identifier must not collapse into a fake unique
    /// catalog entry. Stage 54: neither claimant enters
    /// the catalog at all — first-wins was still a guess.
    @MainActor
    func testDuplicateGroupContainerCatalogIncomplete()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "DuplicateGroup")
        defer { harness.cleanup() }
        let groupRoot = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup", isDirectory: true)
        for _ in 0..<2 {
            let container = groupRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: container, withIntermediateDirectories: true)
            try AppToolboxHarness.writeContainerMetadata(
                bundleID: "group.com.example.fixture",
                at: container)
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let snapshot = try await harness.service.loadCatalog(
            session: session, discover: true,
            includeGroups: true, force: true)
        await harness.service.releaseSession(session)
        XCTAssertFalse(snapshot.complete)
        XCTAssertEqual(
            snapshot.entries.filter {
                $0.instance.isGroupContainer
            }.count, 0)
    }

    /// Gate stage 40: a backup with no copyable part must
    /// fail, never land a complete manifest over an empty
    /// directory that every reread then verifies.
    @MainActor
    func testCreateBackupNoPartsFails() async throws {
        let harness = try AppToolboxHarness(
            name: "BackupNoParts")
        defer { harness.cleanup() }
        for part in ["Documents", "Library"] {
            try FileManager.default.removeItem(
                at: harness.containerURL
                    .appendingPathComponent(part))
        }
        let backend = AppToolboxIntentBackend(
            service: harness.service)
        do {
            _ = try await backend.backupApp(
                bundleID: harness.bundleID)
            XCTFail("Empty backup must not succeed")
        } catch {
            // Any honest failure; never a verified receipt.
        }
    }

    /// Gate stage 41: a case-variant group identifier is
    /// the same group — two containers claiming it must not
    /// enter the catalog as two complete group entries.
    /// Stage 54: neither spelling's container is kept.
    @MainActor
    func testCaseVariantDuplicateGroupCatalogIncomplete()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "CaseVariantGroup")
        defer { harness.cleanup() }
        let groupRoot = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup", isDirectory: true)
        for groupID in ["group.com.example.fixture",
                        "GROUP.com.example.fixture"] {
            let container = groupRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(
                at: container, withIntermediateDirectories: true)
            try AppToolboxHarness.writeContainerMetadata(
                bundleID: groupID, at: container)
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let snapshot = try await harness.service.loadCatalog(
            session: session, discover: true,
            includeGroups: true, force: true)
        await harness.service.releaseSession(session)
        XCTAssertFalse(snapshot.complete)
        XCTAssertEqual(
            snapshot.entries.filter {
                $0.instance.isGroupContainer
            }.count, 0)
    }

    /// Gate stage 54: an ambiguous group identity must not
    /// resolve to the first claimant anywhere — not in the
    /// app instance's group paths (a restore would write
    /// into the guessed container), not in the direct
    /// group lookup. The plan names it dropped instead.
    @MainActor
    func testAmbiguousGroupResolvesToNeither()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "AmbiguousGroup")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupRoot = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup", isDirectory: true)
        for _ in 0..<2 {
            let container = groupRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try fm.createDirectory(
                at: container, withIntermediateDirectories: true)
            try AppToolboxHarness.writeContainerMetadata(
                bundleID: "group.com.example.fixture",
                at: container)
        }
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        XCTAssertTrue(
            instance.appGroupPaths.isEmpty,
            "ambiguous group must not resolve to a claimant: \(instance.appGroupPaths)")
        XCTAssertTrue(
            try session.resolver.resolveInstances(
                forBundleID: "group.com.example.fixture"
            ).isEmpty,
            "direct group lookup must not guess a claimant")
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: dir, target: instance))
        await harness.service.releaseSession(session)
        XCTAssertTrue(plan.groupsToRestore.isEmpty)
        XCTAssertEqual(
            plan.droppedGroups,
            ["group.com.example.fixture"])
    }

    /// Gate stage 54: a descriptor group in neither
    /// groupsToRestore nor droppedGroups (explicit-subset
    /// plan) is named in the result warnings, so the
    /// receipt reads partial — the omitted-part shape.
    @MainActor
    func testOmittedDescriptorGroupWarnsPartial()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "OmittedGroup")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: dir, target: instance,
                includeGroups: []))
        XCTAssertTrue(plan.groupsToRestore.isEmpty)
        XCTAssertTrue(plan.droppedGroups.isEmpty)
        let receipt = try await harness.service
            .executeRestore(session: session, plan: plan)
        await harness.service.releaseSession(session)
        XCTAssertTrue(
            receipt.result.warnings.contains {
                $0.contains(
                    "Declared App Groups not restored")
                    && $0.contains(
                        "group.com.example.fixture")
            },
            "warnings: \(receipt.result.warnings)")
        XCTAssertFalse(receipt.isFullyVerified)
    }

    /// Gate stage 55: generic backup identity markers that
    /// disagree declare an ambiguous target; inspect picked
    /// the first marker and restore verified inside that
    /// guessed container. Agreeing markers still inspect.
    @MainActor
    func testDisagreeingDeclaredBundleIDsRefused()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "DeclaredAmbiguous")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "generic-backup", isDirectory: true)
        try fm.createDirectory(
            at: dir.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("doc".utf8).write(
            to: dir.appendingPathComponent(
                "Documents/doc.txt"))
        func writePlist(
            _ dict: [String: Any], _ name: String
        ) throws {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
                .write(to: dir.appendingPathComponent(name))
        }
        try writePlist(
            ["MCMMetadataIdentifier": "com.example.alpha"],
            AppPathSafety.containerMetadataStandInName)
        try writePlist(
            ["MCMMetadataIdentifier": "com.example.beta"],
            AppPathSafety.containerMetadataFileName)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: dir),
            "disagreeing markers must not guess a target")
        try writePlist(
            ["MCMMetadataIdentifier": "COM.EXAMPLE.ALPHA"],
            AppPathSafety.containerMetadataFileName)
        let descriptors = try BackupImporter()
            .inspectBackup(at: dir)
        XCTAssertEqual(
            descriptors.first?.bundleID.lowercased(),
            "com.example.alpha")

        // Archive shape: markers anywhere in the tree.
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let archive = harness.root.appendingPathComponent(
            "ambiguous.zip")
        try ArchiveEngine.createZip(entries: [
            entry(
                BackupImporter.wqManifestFileName,
                try plistData(
                    ["BundleID": "com.example.alpha"])),
            entry(
                AppPathSafety.containerMetadataFileName,
                try plistData([
                    "MCMMetadataIdentifier":
                        "com.example.beta"
                ])),
            entry(
                "Documents/doc.txt",
                Data("doc".utf8)),
        ]).write(to: archive)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: archive),
            "disagreeing archive markers must not guess")

        let dupMarker = harness.root.appendingPathComponent(
            "dup-marker.adbk")
        try ArchiveEngine.createZip(entries: [
            entry(
                "Binfo.plist",
                try plistData(["id": "com.example.alpha"])),
            entry(
                "Binfo.plist",
                try plistData(["id": "com.example.beta"])),
            entry(
                "com.example.alpha/Documents/doc.txt",
                Data("doc".utf8)),
        ]).write(to: dupMarker)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: dupMarker),
            "differing duplicate Binfo entries must not guess")
    }

    /// Gate stage 55: every LiveContainer shared-group root
    /// is scanned; returning the first dropped the other
    /// root's guests while the catalog read complete.
    @MainActor
    func testAllLiveContainerSharedGroupsScanned()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "LCSharedGroups",
            bundleID: "com.example.LiveContainer")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupRoot = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup", isDirectory: true)
        let roots: [(String, String)] = [
            ("group.com.example.livecontainer.shared",
             "com.example.guestone"),
            ("group.com.example.sidestore.shared",
             "com.example.guesttwo"),
        ]
        for (groupID, guestID) in roots {
            let container = groupRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            let guest = container.appendingPathComponent(
                "LiveContainer/Data/Application/\(UUID().uuidString)",
                isDirectory: true)
            try fm.createDirectory(
                at: guest, withIntermediateDirectories: true)
            try AppToolboxHarness.writeContainerMetadata(
                bundleID: groupID, at: container)
            try PropertyListSerialization.data(
                fromPropertyList: [
                    "appIdentifier": guestID,
                    "name": guestID,
                ],
                format: .xml, options: 0)
                .write(to: guest.appendingPathComponent(
                    "LCContainerInfo.plist"))
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instances = try session.resolver
            .resolveAllInstances()
        await harness.service.releaseSession(session)
        let guestIDs = Set(instances.map(\.bundleID))
        XCTAssertTrue(
            guestIDs.contains("com.example.guestone"),
            "guests: \(guestIDs)")
        XCTAssertTrue(
            guestIDs.contains("com.example.guesttwo"),
            "second shared root's guest must be found: \(guestIDs)")
    }

    /// Gate stage 55: two .app bundles claiming one bundle
    /// ID resolve to neither bundle path, and extensions
    /// under case-variant parent spellings merge.
    @MainActor
    func testAmbiguousBundlePathAndExtensionMerge()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "AmbiguousBundlePath")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let bundleRoot = harness.root.appendingPathComponent(
            "BundleContainers/Bundle/Application",
            isDirectory: true)
        for _ in 0..<2 {
            let app = bundleRoot.appendingPathComponent(
                "\(UUID().uuidString)/Fixture.app",
                isDirectory: true)
            try fm.createDirectory(
                at: app, withIntermediateDirectories: true)
            try PropertyListSerialization.data(
                fromPropertyList: [
                    "CFBundleIdentifier": harness.bundleID
                ],
                format: .xml, options: 0)
                .write(to: app.appendingPathComponent(
                    "Info.plist"))
        }
        let pluginRoot = harness.root.appendingPathComponent(
            "Containers/Data/PluginKitPlugin",
            isDirectory: true)
        for extID in ["\(harness.bundleID).share",
                      "\(harness.bundleID.uppercased()).other"] {
            let container = pluginRoot.appendingPathComponent(
                UUID().uuidString, isDirectory: true)
            try fm.createDirectory(
                at: container, withIntermediateDirectories: true)
            try AppToolboxHarness.writeContainerMetadata(
                bundleID: extID, at: container)
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first {
                $0.bundleID == harness.bundleID
            })
        await harness.service.releaseSession(session)
        XCTAssertNil(
            instance.bundlePath,
            "ambiguous bundle identity must resolve to neither")
        XCTAssertEqual(instance.extensionPaths.count, 2)
    }

    /// Gate stage 55: Shortcuts restore of a source with
    /// several backups refuses instead of restoring the
    /// newest unchosen one; clearBadge clears every
    /// case-variant row of the one identity.
    @MainActor
    func testIntentRestoreAmbiguousSourceAndBadgeRows()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "IntentAmbiguous")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            harness.bundleID, isDirectory: true)
        for stamp in ["2026-01-01.00_00_00",
                      "2026-01-02.00_00_00"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    stamp, isDirectory: true),
                withIntermediateDirectories: true)
        }
        let backend = AppToolboxIntentBackend(
            service: harness.service)
        do {
            _ = try await backend.restoreBackup(
                backupPath: dir.path)
            XCTFail("ambiguous source must not restore")
        } catch let error as IntentDispatchError {
            guard case .executionFailed = error else {
                XCTFail("expected partial refusal, got \(error)")
                return
            }
        }

        final class FakeBadges: BadgeRepositoryProtocol,
            @unchecked Sendable
        {
            var writtenFor: [String] = []
            func loadBadges(
                displayNameMap: [String: String]
            ) async throws -> [AppBadgeItem] {
                [
                    AppBadgeItem(
                        bundleID: "com.example.App",
                        displayName: "App", badge: "3"),
                    AppBadgeItem(
                        bundleID: "COM.EXAMPLE.APP",
                        displayName: "App", badge: "1"),
                ]
            }
            func setBadge(
                _ value: String, for bundleID: String
            ) async throws -> BadgeWriteResult {
                writtenFor.append(bundleID)
                return BadgeWriteResult(receipt: nil)
            }
            func clearAllBadges() async throws
                -> BadgeWriteResult
            {
                BadgeWriteResult(receipt: nil)
            }
            func loadBackupSnapshot() async throws
                -> BadgeBackupSnapshot? { nil }
            func restoreBackup() async throws
                -> BadgeWriteResult
            {
                BadgeWriteResult(receipt: nil)
            }
        }
        let fake = FakeBadges()
        try await BadgeRepositoryIntentBackend(
            repository: fake)
            .clearBadge(for: "com.example.app")
        XCTAssertEqual(
            Set(fake.writtenFor),
            ["com.example.App", "COM.EXAMPLE.APP"])
    }

    /// Gate stage 55: a stale descriptor index selects
    /// nothing, never the first descriptor.
    @MainActor
    func testStaleDescriptorIndexSelectsNothing()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "StaleDescriptorIndex")
        defer { harness.cleanup() }
        let model = DataBackupViewModel(
            service: harness.service)
        await model.chooseSource(
            try harness.makeNativeBackupDirectory())
        XCTAssertNotNil(model.selectedDescriptor)
        model.draft.descriptorIndex = 5
        XCTAssertNil(model.selectedDescriptor)
    }

    /// Gate stage 56: cross-format markers, disagreeing
    /// native manifests, duplicate declared markers, and
    /// source-root identity markers are ambiguous too —
    /// first-format/first-entry/folder-name guessing
    /// verified a restore of one declared scope while
    /// another was silently omitted.
    @MainActor
    func testCrossFormatAndManifestAmbiguityRefused()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "CrossFormatAmbiguous")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }

        // Folder: Info.plist + Binfo.plist, even agreeing.
        let folder = harness.root.appendingPathComponent(
            "merged-folder", isDirectory: true)
        try fm.createDirectory(
            at: folder, withIntermediateDirectories: true)
        try plistData(["id": "com.example.alpha"]).write(
            to: folder.appendingPathComponent("Info.plist"))
        try plistData(["id": "com.example.alpha"]).write(
            to: folder.appendingPathComponent("Binfo.plist"))
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: folder),
            "two formats in one folder must not guess")

        // Archive: Info.plist + Binfo.plist disagreeing,
        // and Binfo contradicted by container metadata.
        let merged = harness.root.appendingPathComponent(
            "merged.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry("Binfo.plist", try plistData(
                ["id": "com.example.beta"])),
            entry("Data.tar.gz", Data("x".utf8)),
        ]).write(to: merged)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: merged),
            "two formats in one archive must not guess")
        let contradicted = harness.root
            .appendingPathComponent("contradicted.adbk")
        try ArchiveEngine.createZip(entries: [
            entry("Binfo.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry(
                "com.example.alpha/"
                    + AppPathSafety
                        .containerMetadataFileName,
                try plistData([
                    "MCMMetadataIdentifier":
                        "com.example.beta"])),
            entry(
                "com.example.alpha/Documents/doc.txt",
                Data("doc".utf8)),
        ]).write(to: contradicted)
        XCTAssertThrowsError(
            try BackupImporter()
                .inspectBackup(at: contradicted),
            "metadata contradicting Binfo must not guess")
        // Agreeing metadata (and group metadata under the
        // groups tree) still inspects as AppsManager.
        let agreeing = harness.root.appendingPathComponent(
            "agreeing.adbk")
        try ArchiveEngine.createZip(entries: [
            entry("Binfo.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry(
                "com.example.alpha/"
                    + AppPathSafety
                        .containerMetadataFileName,
                try plistData([
                    "MCMMetadataIdentifier":
                        "COM.EXAMPLE.ALPHA"])),
            entry(
                "___groups___/group.com.example.alpha/"
                    + AppPathSafety
                        .containerMetadataFileName,
                try plistData([
                    "MCMMetadataIdentifier":
                        "group.com.example.alpha"])),
            entry(
                "com.example.alpha/Documents/doc.txt",
                Data("doc".utf8)),
        ]).write(to: agreeing)
        XCTAssertEqual(
            try BackupImporter().inspectBackup(at: agreeing)
                .first?.bundleID,
            "com.example.alpha")

        // Duplicate generic marker entries differing: the
        // second declaration must be seen, not the first
        // entry's data read twice.
        let dupDeclared = harness.root
            .appendingPathComponent("dup-declared.zip")
        try ArchiveEngine.createZip(entries: [
            entry(
                BackupImporter.wqManifestFileName,
                try plistData(
                    ["BundleID": "com.example.alpha"])),
            entry(
                BackupImporter.wqManifestFileName,
                try plistData(
                    ["BundleID": "com.example.beta"])),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: dupDeclared)
        XCTAssertThrowsError(
            try BackupImporter()
                .inspectBackup(at: dupDeclared),
            "differing duplicate declared markers must not guess")

        // Native manifests agreeing on bundle but not parts.
        let native = harness.root.appendingPathComponent(
            "native-merged", isDirectory: true)
        for part in ["Documents", "Library"] {
            try fm.createDirectory(
                at: native.appendingPathComponent(
                    part, isDirectory: true),
                withIntermediateDirectories: true)
        }
        let jsonManifest = AppBackupManifest(
            bundleID: "com.example.alpha",
            parts: ["Documents"])
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(jsonManifest).write(
            to: native.appendingPathComponent(
                BackupImporter.manifestFileName))
        try plistData([
            "Complete": true,
            "Format": 1,
            "BundleID": "com.example.alpha",
            "Created": Date(),
            "Parts": ["Documents", "Library"],
        ]).write(to: native.appendingPathComponent(
            BackupImporter.wqManifestFileName))
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: native),
            "manifests disagreeing on parts must not guess")
        try plistData([
            "Complete": true,
            "Format": 1,
            "BundleID": "com.example.alpha",
            "Created": Date(),
            "Parts": ["Documents"],
        ]).write(to: native.appendingPathComponent(
            BackupImporter.wqManifestFileName))
        XCTAssertEqual(
            try BackupImporter().inspectBackup(at: native)
                .first?.bundleID,
            "com.example.alpha")

        // Generic folder: source-root marker contradicts
        // the folder-name fallback over a nested root.
        let generic = harness.root.appendingPathComponent(
            "com.example.alpha", isDirectory: true)
        try fm.createDirectory(
            at: generic.appendingPathComponent(
                "sub/Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try plistData([
            "MCMMetadataIdentifier": "com.example.beta",
        ]).write(to: generic.appendingPathComponent(
            AppPathSafety.containerMetadataStandInName))
        XCTAssertEqual(
            try BackupImporter().inspectBackup(at: generic)
                .first?.bundleID,
            "com.example.beta",
            "source-root marker, not folder name, declares it")
    }

    /// Gate stage 56: a LiveContainer shared-group root
    /// with no identified host holds unscanned guests;
    /// the catalog must not read complete over them.
    @MainActor
    func testOrphanLiveContainerSharedGroupUnreadable()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "LCOrphanSharedGroup")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let container = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/\(UUID().uuidString)",
            isDirectory: true)
        let guest = container.appendingPathComponent(
            "LiveContainer/Data/Application/\(UUID().uuidString)",
            isDirectory: true)
        try fm.createDirectory(
            at: guest, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID:
                "group.com.example.livecontainer.shared",
            at: container)
        try PropertyListSerialization.data(
            fromPropertyList: [
                "appIdentifier": harness.bundleID,
                "name": "guest",
            ],
            format: .xml, options: 0)
            .write(to: guest.appendingPathComponent(
                "LCContainerInfo.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let diagnostics = try session.resolver
            .resolveAllInstancesWithDiagnostics()
        await harness.service.releaseSession(session)
        XCTAssertGreaterThan(
            diagnostics.liveContainerGuestsUnreadable, 0,
            "orphan shared-group guests are unchecked")
    }

    /// Gate stage 57: native markers inside archives,
    /// present-but-invalid format markers, dual-manifest
    /// hash omission, generic-archive ignored entries,
    /// and an inaccessible LC shared group are ambiguous
    /// or unchecked too — none may verify complete.
    @MainActor
    func testNativeArchiveMarkersAndInvalidMarkersRefused()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "NativeArchiveMarkers")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        func manifestData(
            bundleID: String,
            partHashes: [String: String]? = nil
        ) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(AppBackupManifest(
                bundleID: bundleID,
                parts: ["Documents"],
                partHashes: partHashes))
        }

        // Archive: Info.plist + native manifest, agreeing.
        let crossFormat = harness.root.appendingPathComponent(
            "cross-format.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry(BackupImporter.manifestFileName,
                  try manifestData(
                    bundleID: "com.example.alpha")),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: crossFormat)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: crossFormat),
            "native + IconTweak2 in one archive must not guess")

        // Archive: Info.plist + .wqbackup.plist, agreeing.
        let crossWQ = harness.root.appendingPathComponent(
            "cross-wq.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry(BackupImporter.wqManifestFileName,
                  try plistData(
                    ["BundleID": "com.example.alpha"])),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: crossWQ)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: crossWQ),
            "native WQ + IconTweak2 must not guess")

        // Zipped native backup: manifest identity wins
        // over the archive filename, and still inspects.
        let zippedNative = harness.root.appendingPathComponent(
            "com.example.alpha.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try manifestData(
                    bundleID: "com.example.beta")),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: zippedNative)
        XCTAssertEqual(
            try BackupImporter().inspectBackup(at: zippedNative)
                .first?.bundleID,
            "com.example.beta",
            "manifest identity, not filename, declares it")

        // Present marker with no id refuses instead of
        // falling through to the other format/generic.
        let noID = harness.root.appendingPathComponent(
            "no-id.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", try plistData(
                ["displayName": "Alpha"])),
            entry("Binfo.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry("com.example.alpha/Documents/doc.txt",
                  Data("doc".utf8)),
        ]).write(to: noID)
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: noID),
            "Info.plist without id is an invalid marker")
        let noIDFolder = harness.root.appendingPathComponent(
            "com.example.alpha", isDirectory: true)
        try fm.createDirectory(
            at: noIDFolder.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try plistData(["displayName": "Alpha"]).write(
            to: noIDFolder.appendingPathComponent(
                "Binfo.plist"))
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: noIDFolder),
            "Binfo.plist without id must not fall to generic")

        // Dual manifests: hashes on one side only are a
        // disagreement, not agreement by omission.
        let native = harness.root.appendingPathComponent(
            "native-hashes", isDirectory: true)
        try fm.createDirectory(
            at: native.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try manifestData(bundleID: "com.example.alpha")
            .write(to: native.appendingPathComponent(
                BackupImporter.manifestFileName))
        try plistData([
            "Complete": true,
            "Format": 1,
            "BundleID": "com.example.alpha",
            "Created": Date(),
            "Parts": ["Documents"],
            "PartHashes": ["Documents": "abc"],
        ]).write(to: native.appendingPathComponent(
            BackupImporter.wqManifestFileName))
        XCTAssertThrowsError(
            try BackupImporter().inspectBackup(at: native),
            "one-sided part hashes must not be dropped")
        try manifestData(
            bundleID: "com.example.alpha",
            partHashes: ["Documents": "abc"])
            .write(to: native.appendingPathComponent(
                BackupImporter.manifestFileName))
        XCTAssertEqual(
            try BackupImporter().inspectBackup(at: native)
                .first?.bundleID,
            "com.example.alpha",
            "agreeing dual manifests still inspect")

        // Generic archive: entries outside the parts are
        // named ignored, not silently omitted.
        let generic = harness.root.appendingPathComponent(
            "com.example.alpha-generic.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry("extra.txt", Data("x".utf8)),
            entry(
                "___groups___/group.com.example.alpha/file.txt",
                Data("g".utf8)),
        ]).write(to: generic)
        let genericDescriptor = try XCTUnwrap(
            BackupImporter().inspectBackup(at: generic).first)
        XCTAssertTrue(
            genericDescriptor.ignoredEntries
                .contains("extra.txt"))
        XCTAssertTrue(
            genericDescriptor.ignoredEntries
                .contains("___groups___"))

        // Identified LC shared group whose path cannot be
        // accessed is unchecked, not guest-free.
        struct GroupDenyingAccess:
            AppContainerAccessProtocol
        {
            let deniedPath: String
            func ensureAccess(to path: String) -> Bool {
                path != deniedPath
                    && FileManager.default
                        .fileExists(atPath: path)
            }
            func listContainerPaths(
                in rootPath: String
            ) -> [String] {
                DirectPosixContainerAccess()
                    .listContainerPaths(in: rootPath)
            }
        }
        let groupContainer = harness.root
            .appendingPathComponent(
                "Containers/Shared/AppGroup/\(UUID().uuidString)",
                isDirectory: true)
        try fm.createDirectory(
            at: groupContainer.appendingPathComponent(
                "LiveContainer/Data/Application",
                isDirectory: true),
            withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID:
                "group.com.example.livecontainer.shared",
            at: groupContainer)
        let resolver = InstanceResolver(
            roots: AppContainerRoots(
                deviceID: "fixture-device",
                applicationDataRoot:
                    harness.applicationDataRoot.path,
                pluginDataRoot: harness.root
                    .appendingPathComponent(
                        "Containers/Data/PluginKitPlugin")
                    .path,
                appGroupRoot: harness.root
                    .appendingPathComponent(
                        "Containers/Shared/AppGroup").path,
                bundleRoot: harness.root
                    .appendingPathComponent(
                        "BundleContainers/Bundle/Application")
                    .path,
                launchServicesStorePath: nil),
            access: GroupDenyingAccess(
                deniedPath: AppPathSafety.canonicalPath(
                    groupContainer.path)))
        let diagnostics = try resolver
            .resolveAllInstancesWithDiagnostics()
        XCTAssertGreaterThan(
            diagnostics.liveContainerGuestsUnreadable, 0,
            "inaccessible LC shared group is unchecked")
    }

    /// Gate stage 58: declared manifest scope in generic
    /// archives/folders, Group/extra-part trees outside
    /// the restored parts, stray ADBK/IconTweak entries,
    /// and non-regular identity markers must not verify
    /// complete or guess a target.
    @MainActor
    func testDeclaredScopeAndStrayEntriesNotVerified()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "DeclaredScopeStrays")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        func manifestData(
            parts: [String],
            complete: Bool = true
        ) throws -> Data {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            return try encoder.encode(AppBackupManifest(
                complete: complete,
                bundleID: "com.example.alpha",
                parts: parts))
        }
        let importer = BackupImporter()

        // Generic zip: Group tree with no marker making
        // it a part is named ignored, not kept silently.
        let groupZip = harness.root.appendingPathComponent(
            "com.example.alpha-group.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry(
                "Group/group.com.example.alpha/Library/p.txt",
                Data("g".utf8)),
        ]).write(to: groupZip)
        let groupDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: groupZip).first)
        XCTAssertEqual(groupDescriptor.parts, ["Documents"])
        XCTAssertTrue(
            groupDescriptor.ignoredEntries.contains("Group"),
            "\(groupDescriptor.ignoredEntries)")

        // Zipped native: declared Library missing refuses;
        // extra Library outside declared Documents is
        // named ignored and parts follow the manifest.
        let missingPart = harness.root
            .appendingPathComponent("missing-part.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try manifestData(
                    parts: ["Documents", "Library"])),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: missingPart)
        XCTAssertThrowsError(
            try importer.inspectBackup(at: missingPart),
            "declared part missing must not inspect generic")
        let extraPart = harness.root
            .appendingPathComponent("extra-part.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try manifestData(parts: ["Documents"])),
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry("Library/p.txt", Data("lib".utf8)),
        ]).write(to: extraPart)
        let extraDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: extraPart).first)
        XCTAssertEqual(extraDescriptor.parts, ["Documents"])
        XCTAssertTrue(
            extraDescriptor.ignoredEntries
                .contains("Library"))
        XCTAssertEqual(
            extraDescriptor.defaultMergeSemantics,
            .exactRestore)
        // Incomplete manifest refuses, not generic.
        let incomplete = harness.root
            .appendingPathComponent("incomplete.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try manifestData(
                    parts: ["Documents"],
                    complete: false)),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: incomplete)
        XCTAssertThrowsError(
            try importer.inspectBackup(at: incomplete))

        // WQ scope in a zip: Parts declare Library, so a
        // Documents-only archive refuses; identity-only
        // WQ still inspects generic.
        let wqScope = harness.root
            .appendingPathComponent("wq-scope.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.wqManifestFileName,
                  try plistData([
                    "Complete": true,
                    "Format": 1,
                    "BundleID": "com.example.alpha",
                    "Created": Date(),
                    "Parts": ["Documents", "Library"],
                  ])),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: wqScope)
        XCTAssertThrowsError(
            try importer.inspectBackup(at: wqScope))
        let wqIdentity = harness.root
            .appendingPathComponent("wq-identity.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.wqManifestFileName,
                  try plistData([
                    "BundleID": "com.example.alpha",
                  ])),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: wqIdentity)
        XCTAssertEqual(
            try importer.inspectBackup(at: wqIdentity)
                .first?.bundleID,
            "com.example.alpha")

        // ADBK archive strays are named ignored.
        let adbk = harness.root
            .appendingPathComponent("stray.adbk")
        try ArchiveEngine.createZip(entries: [
            entry("Binfo.plist", try plistData(
                ["id": "com.example.alpha"])),
            entry(
                "com.example.alpha/Documents/doc.txt",
                Data("doc".utf8)),
            entry(
                "com.example.alpha/Stray/file.txt",
                Data("s".utf8)),
            entry("notes.txt", Data("n".utf8)),
        ]).write(to: adbk)
        let adbkDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: adbk).first)
        XCTAssertTrue(adbkDescriptor.ignoredEntries
            .contains("notes.txt"))
        XCTAssertTrue(adbkDescriptor.ignoredEntries
            .contains("com.example.alpha/Stray"))

        // IconTweak2 archive: undeclared group archive
        // and strays are named ignored.
        let it2 = harness.root
            .appendingPathComponent("stray-it2.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", try plistData([
                "id": "com.example.alpha",
                "groups": ["group.com.example.alpha"],
            ])),
            entry("Data.tar.gz", Data("d".utf8)),
            entry(
                "Group-group.com.example.alpha.tar.gz",
                Data("g".utf8)),
            entry(
                "Group-group.com.example.other.tar.gz",
                Data("o".utf8)),
            entry("readme.txt", Data("r".utf8)),
        ]).write(to: it2)
        let it2Descriptor = try XCTUnwrap(
            importer.inspectBackup(at: it2).first)
        XCTAssertTrue(it2Descriptor.ignoredEntries
            .contains(
                "Group-group.com.example.other.tar.gz"))
        XCTAssertTrue(it2Descriptor.ignoredEntries
            .contains("readme.txt"))
        XCTAssertFalse(it2Descriptor.ignoredEntries
            .contains(
                "Group-group.com.example.alpha.tar.gz"))

        // Nested generic folder: sibling stray beside
        // the wrapper is named; a symlink identity
        // marker refuses instead of guessing.
        let nested = harness.root.appendingPathComponent(
            "com.example.alpha-nested", isDirectory: true)
        try fm.createDirectory(
            at: nested.appendingPathComponent(
                "wrapper/Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("stray".utf8).write(
            to: nested.appendingPathComponent("stray.txt"))
        let nestedDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: nested).first)
        XCTAssertTrue(
            nestedDescriptor.ignoredEntries
                .contains("stray.txt"),
            "\(nestedDescriptor.ignoredEntries)")
        try fm.createSymbolicLink(
            at: nested.appendingPathComponent(
                "wrapper/\(BackupImporter.wqManifestFileName)"),
            withDestinationURL: nested
                .appendingPathComponent("stray.txt"))
        XCTAssertThrowsError(
            try importer.inspectBackup(at: nested),
            "symlink identity marker must not fall through")
    }

    /// Gate stage 59: declared scope must survive every
    /// surface — identity-only WQ folders inspect like
    /// their zips, native folder scope validates at
    /// inspect, a declared-complete generic backup purges
    /// absent parts under exactRestore, staging prunes to
    /// the descriptor scope, and a swapped/corrupt marker
    /// refuses staging instead of dropping its scope.
    @MainActor
    func testDeclaredScopeSurvivesFolderStageAndPurge()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "DeclaredScope59")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let importer = BackupImporter()
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }

        // Identity-only WQ folder (app and group) inspects
        // generic, like the zip form.
        let identityFolder = harness.root
            .appendingPathComponent(
                "identity-folder", isDirectory: true)
        try fm.createDirectory(
            at: identityFolder.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try plistData(["BundleID": "com.example.alpha"])
            .write(to: identityFolder.appendingPathComponent(
                BackupImporter.wqManifestFileName))
        let identityDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: identityFolder).first)
        XCTAssertEqual(
            identityDescriptor.bundleID, "com.example.alpha")
        XCTAssertEqual(identityDescriptor.parts, ["Documents"])

        let groupFolder = harness.root
            .appendingPathComponent(
                "identity-group", isDirectory: true)
        try fm.createDirectory(
            at: groupFolder.appendingPathComponent(
                "Group/Library", isDirectory: true),
            withIntermediateDirectories: true)
        try plistData(
            ["BundleID": "group.com.example.alpha"])
            .write(to: groupFolder.appendingPathComponent(
                BackupImporter.wqManifestFileName))
        let groupDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: groupFolder).first)
        XCTAssertEqual(
            groupDescriptor.bundleID,
            "group.com.example.alpha")
        XCTAssertEqual(groupDescriptor.parts, ["Group"])

        // Incomplete native folder refuses at inspect.
        let incompleteFolder = harness.root
            .appendingPathComponent(
                "incomplete-native", isDirectory: true)
        try fm.createDirectory(
            at: incompleteFolder.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        try encoder.encode(AppBackupManifest(
            complete: false,
            bundleID: "com.example.alpha",
            parts: ["Documents"]))
            .write(to: incompleteFolder
                .appendingPathComponent(
                    BackupImporter.manifestFileName))
        XCTAssertThrowsError(
            try importer.inspectBackup(at: incompleteFolder),
            "incomplete native manifest must not inspect")

        // Zipped native Documents-only: exact default
        // plans the Library purge, and staging prunes the
        // undeclared Library tree out of the staged scope.
        let zipURL = harness.root.appendingPathComponent(
            "declared-complete.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try encoder.encode(AppBackupManifest(
                    bundleID: harness.bundleID,
                    parts: ["Documents"]))),
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry("Library/p.txt", Data("lib".utf8)),
            entry("Stray/s.txt", Data("s".utf8)),
        ]).write(to: zipURL)
        let zipDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: zipURL).first)
        XCTAssertEqual(
            zipDescriptor.defaultMergeSemantics,
            .exactRestore)
        let staged = try importer.stageBackup(
            descriptor: zipDescriptor,
            into: harness.root.appendingPathComponent(
                "stage59", isDirectory: true))
        defer {
            try? fm.removeItem(at: staged.stagingRootURL)
        }
        XCTAssertEqual(staged.restoredParts, ["Documents"])
        XCTAssertFalse(fm.fileExists(
            atPath: staged.dataPartRootURL
                .appendingPathComponent("Library").path),
            "undeclared part must not stage")
        XCTAssertFalse(fm.fileExists(
            atPath: staged.dataPartRootURL
                .appendingPathComponent("Stray").path),
            "stray tree must not stage")

        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver
                .resolveAllInstances().first)
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: zipURL,
                target: instance,
                mergeSemantics: nil,
                computeDiff: false))
        await harness.service.releaseSession(session)
        XCTAssertEqual(plan.partsToRestore, ["Documents"])
        XCTAssertEqual(
            plan.partsToPurge, ["Library"],
            "declared-complete exact must purge absent parts")

        // A marker swapped for a symlink, or a corrupt WQ
        // marker, refuses staging instead of staging
        // generic over its dropped scope.
        let swapped = harness.root.appendingPathComponent(
            "swapped-marker", isDirectory: true)
        try fm.createDirectory(
            at: swapped.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("x".utf8).write(
            to: swapped.appendingPathComponent("target.txt"))
        try fm.createSymbolicLink(
            at: swapped.appendingPathComponent(
                BackupImporter.manifestFileName),
            withDestinationURL: swapped
                .appendingPathComponent("target.txt"))
        let forged = ImportedBackupDescriptor(
            format: .directory,
            sourcePath: swapped.path,
            bundleID: "com.example.alpha",
            displayName: "alpha",
            parts: ["Documents"])
        XCTAssertThrowsError(
            try importer.stageBackup(
                descriptor: forged,
                into: harness.root.appendingPathComponent(
                    "stage59b", isDirectory: true)),
            "symlink manifest must refuse staging")
        try fm.removeItem(at: swapped.appendingPathComponent(
            BackupImporter.manifestFileName))
        try Data("not a plist".utf8).write(
            to: swapped.appendingPathComponent(
                BackupImporter.wqManifestFileName))
        XCTAssertThrowsError(
            try importer.stageBackup(
                descriptor: forged,
                into: harness.root.appendingPathComponent(
                    "stage59c", isDirectory: true)),
            "corrupt WQ marker must refuse staging")
    }

    /// Gate stage 60: declared scope equals staged,
    /// planned and purged scope on every surface — a
    /// stale exact plan purging a subset refuses, pruned
    /// strays are named in staged/plan/export verdicts,
    /// root markers beside a wrapper are not ignored
    /// strays, app+Group+marker roots stage, wrapped
    /// group backups stage, and an intermediate-wrapper
    /// declared scope is read at inspect.
    @MainActor
    func testDeclaredScopeEqualsStagedPlannedPurged()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "DeclaredScope60")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let importer = BackupImporter()
        func plistData(
            _ dict: [String: Any]
        ) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: dict,
                format: .xml, options: 0)
        }
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601

        // Stale exact plan purging nothing for a
        // declared-complete Documents-only backup
        // refuses before any safety backup.
        let zipURL = harness.root.appendingPathComponent(
            "declared60.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.manifestFileName,
                  try encoder.encode(AppBackupManifest(
                    bundleID: harness.bundleID,
                    parts: ["Documents"]))),
            entry("Documents/doc.txt", Data("doc".utf8)),
        ]).write(to: zipURL)
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver
                .resolveAllInstances().first)
        let stalePlan = AppRestorePlan(
            target: instance,
            backupSourcePath: zipURL.path,
            format: .genericZip,
            mergeSemantics: .exactRestore,
            partsToRestore: ["Documents"],
            partsToPurge: [],
            protectedEntries: instance.protectedEntryNames)
        do {
            _ = try await harness.service.executeRestore(
                session: session, plan: stalePlan)
            XCTFail("subset purge must throw")
        } catch {
            // Expected.
        }
        let history = try harness.service.backupHistory(
            session: session, instance: instance)
        XCTAssertTrue(history.records.isEmpty)

        // Wrapped generic zip: root identity marker is
        // kept, a root stray is named ignored.
        let wrapped = harness.root.appendingPathComponent(
            "wrapped60.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.wqManifestFileName,
                  try plistData([
                    "BundleID": "com.example.alpha",
                  ])),
            entry("wrapper/Documents/doc.txt",
                  Data("doc".utf8)),
            entry("stray.txt", Data("s".utf8)),
        ]).write(to: wrapped)
        let wrappedDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: wrapped).first)
        XCTAssertFalse(
            wrappedDescriptor.ignoredEntries.contains(
                BackupImporter.wqManifestFileName),
            "\(wrappedDescriptor.ignoredEntries)")
        XCTAssertTrue(
            wrappedDescriptor.ignoredEntries
                .contains("stray.txt"))

        // App parts beside a Group tree and identity
        // marker inspect and stage as an app backup,
        // Group named ignored (archive and folder).
        let appGroupZip = harness.root
            .appendingPathComponent("app-group60.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.wqManifestFileName,
                  try plistData([
                    "BundleID": "com.example.alpha",
                  ])),
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry("Group/file.txt", Data("g".utf8)),
        ]).write(to: appGroupZip)
        let appGroupDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: appGroupZip).first)
        XCTAssertEqual(appGroupDescriptor.parts, ["Documents"])
        XCTAssertTrue(
            appGroupDescriptor.ignoredEntries
                .contains("Group"))
        let appGroupStaged = try importer.stageBackup(
            descriptor: appGroupDescriptor,
            into: harness.root.appendingPathComponent(
                "stage60a", isDirectory: true))
        try? fm.removeItem(
            at: appGroupStaged.stagingRootURL)
        XCTAssertEqual(
            appGroupStaged.restoredParts, ["Documents"])

        // Wrapped group zip/folder: marker at the root,
        // Group under a wrapper, stages.
        let groupZip = harness.root.appendingPathComponent(
            "group60.zip")
        try ArchiveEngine.createZip(entries: [
            entry(BackupImporter.wqManifestFileName,
                  try plistData([
                    "BundleID": "group.com.example.alpha",
                  ])),
            entry("wrapper/Group/file.txt",
                  Data("g".utf8)),
        ]).write(to: groupZip)
        let groupDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: groupZip).first)
        XCTAssertEqual(groupDescriptor.parts, ["Group"])
        let groupStaged = try importer.stageBackup(
            descriptor: groupDescriptor,
            into: harness.root.appendingPathComponent(
                "stage60b", isDirectory: true))
        try? fm.removeItem(at: groupStaged.stagingRootURL)
        XCTAssertEqual(groupStaged.restoredParts, ["Group"])
        let groupFolder = harness.root.appendingPathComponent(
            "group-folder60", isDirectory: true)
        try fm.createDirectory(
            at: groupFolder.appendingPathComponent(
                "wrapper/Group", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("g".utf8).write(
            to: groupFolder.appendingPathComponent(
                "wrapper/Group/file.txt"))
        try plistData(
            ["BundleID": "group.com.example.alpha"])
            .write(to: groupFolder.appendingPathComponent(
                BackupImporter.wqManifestFileName))
        let groupFolderDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: groupFolder).first)
        XCTAssertEqual(groupFolderDescriptor.parts, ["Group"])
        let groupFolderStaged = try importer.stageBackup(
            descriptor: groupFolderDescriptor,
            into: harness.root.appendingPathComponent(
                "stage60c", isDirectory: true))
        try? fm.removeItem(
            at: groupFolderStaged.stagingRootURL)

        // Intermediate-wrapper declared scope is read:
        // descriptor follows the manifest, extra part
        // named ignored.
        let intermediate = harness.root
            .appendingPathComponent(
                "intermediate60", isDirectory: true)
        try fm.createDirectory(
            at: intermediate.appendingPathComponent(
                "a/b/Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: intermediate.appendingPathComponent(
                "a/b/Library", isDirectory: true),
            withIntermediateDirectories: true)
        try encoder.encode(AppBackupManifest(
            bundleID: "com.example.alpha",
            parts: ["Documents"]))
            .write(to: intermediate.appendingPathComponent(
                "a/\(BackupImporter.manifestFileName)"))
        let intermediateDescriptor = try XCTUnwrap(
            importer.inspectBackup(at: intermediate).first)
        XCTAssertEqual(
            intermediateDescriptor.parts, ["Documents"])
        XCTAssertEqual(
            intermediateDescriptor.defaultMergeSemantics,
            .exactRestore)
        XCTAssertTrue(
            intermediateDescriptor.ignoredEntries
                .contains("Library"),
            "\(intermediateDescriptor.ignoredEntries)")

        // IconTweak2 data archive stray tree is pruned
        // and named in staged warnings, the plan, and
        // the export verdict.
        let it2 = harness.root.appendingPathComponent(
            "it2-60", isDirectory: true)
        try fm.createDirectory(
            at: it2, withIntermediateDirectories: true)
        try plistData(["id": harness.bundleID])
            .write(to: it2.appendingPathComponent(
                "Info.plist"))
        try ArchiveEngine.createTarGzip(entries: [
            entry("Documents/doc.txt", Data("doc".utf8)),
            entry("Library/lib.txt", Data("lib".utf8)),
            entry("Stray/s.txt", Data("s".utf8)),
        ]).write(to: it2.appendingPathComponent(
            "Data.tar.gz"))
        let it2Descriptor = try XCTUnwrap(
            importer.inspectBackup(at: it2).first)
        let it2Staged = try importer.stageBackup(
            descriptor: it2Descriptor,
            into: harness.root.appendingPathComponent(
                "stage60d", isDirectory: true))
        try? fm.removeItem(at: it2Staged.stagingRootURL)
        XCTAssertTrue(
            it2Staged.warnings.contains {
                $0.contains("Stray")
            },
            "\(it2Staged.warnings)")
        let it2Plan = try await harness.service
            .planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: it2, target: instance))
        XCTAssertTrue(
            it2Plan.warnings.contains {
                $0.contains("Stray")
            },
            "\(it2Plan.warnings)")
        await harness.service.releaseSession(session)

        let model = DataBackupViewModel(
            service: harness.service)
        await model.chooseSource(it2)
        await model.stageCurrentImport()
        await model.exportStagedArchive(format: .zip)
        guard case .partial(let message) = model.outcome
        else {
            XCTFail(
                "export with pruned stray must be partial, got \(String(describing: model.outcome))")
            return
        }
        XCTAssertTrue(message.contains("Stray"), message)
    }

    /// Gate stage 61: a multi-level wrapped generic zip
    /// names only the strays beside each wrapper level —
    /// ancestor directory entries and an intermediate
    /// identity marker are kept chain content, not
    /// ignored entries (the folder sibling rule).
    func testMultiLevelWrappedZipIgnoredEntries()
        throws
    {
        let harness = try AppToolboxHarness(
            name: "WrappedZip61")
        defer { harness.cleanup() }
        let importer = BackupImporter()
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        func dirEntry(_ name: String) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .directory,
                size: 0, permissions: 0o755, data: nil)
        }
        let marker = try PropertyListSerialization.data(
            fromPropertyList: [
                "BundleID": "com.example.alpha",
            ], format: .xml, options: 0)
        let zipURL = harness.root.appendingPathComponent(
            "wrapped61.zip")
        try ArchiveEngine.createZip(entries: [
            dirEntry("a/"),
            dirEntry("a/b/"),
            entry("a/\(BackupImporter.wqManifestFileName)",
                  marker),
            entry("a/b/Documents/doc.txt",
                  Data("doc".utf8)),
            entry("a/stray.txt", Data("s".utf8)),
            entry("top-stray.txt", Data("t".utf8)),
        ]).write(to: zipURL)
        let descriptor = try XCTUnwrap(
            importer.inspectBackup(at: zipURL).first)
        XCTAssertEqual(descriptor.parts, ["Documents"])
        XCTAssertEqual(
            descriptor.ignoredEntries,
            ["a/stray.txt", "top-stray.txt"],
            "\(descriptor.ignoredEntries)")
        let staged = try importer.stageBackup(
            descriptor: descriptor,
            into: harness.root.appendingPathComponent(
                "stage61", isDirectory: true))
        try? FileManager.default.removeItem(
            at: staged.stagingRootURL)
        XCTAssertEqual(staged.restoredParts, ["Documents"])
        XCTAssertTrue(staged.warnings.isEmpty)
    }

    /// Gate stage 62: keychain content present but
    /// undeclared (or declared but missing, or present
    /// unreadable) is omitted from restore/export and
    /// must read hasKeychain; a present empty array is
    /// zero items and must not.
    func testKeychainOmissionShapes() throws {
        let harness = try AppToolboxHarness(
            name: "Keychain62")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let importer = BackupImporter()
        func inspect(
            _ name: String, declared: Bool?,
            keychain: Data?
        ) throws -> ImportedBackupDescriptor {
            let dir = harness.root.appendingPathComponent(
                name, isDirectory: true)
            try fm.createDirectory(
                at: dir, withIntermediateDirectories: true)
            var info: [String: Any] = [
                "id": harness.bundleID]
            if let declared { info["keychain"] = declared }
            try PropertyListSerialization.data(
                fromPropertyList: info,
                format: .xml, options: 0)
                .write(to: dir.appendingPathComponent(
                    "Info.plist"))
            if let keychain {
                try keychain.write(
                    to: dir.appendingPathComponent(
                        "Keychain.plist"))
            }
            return try XCTUnwrap(
                importer.inspectBackup(at: dir).first)
        }
        let items = try PropertyListSerialization.data(
            fromPropertyList: [["item": "x"]],
            format: .xml, options: 0)
        let empty = try PropertyListSerialization.data(
            fromPropertyList: [Any](),
            format: .xml, options: 0)
        XCTAssertTrue(try inspect(
            "undeclared", declared: nil,
            keychain: items).hasKeychain)
        XCTAssertTrue(try inspect(
            "declared-missing", declared: true,
            keychain: nil).hasKeychain)
        XCTAssertTrue(try inspect(
            "garbage", declared: false,
            keychain: Data("not a plist".utf8))
            .hasKeychain)
        XCTAssertFalse(try inspect(
            "empty", declared: true,
            keychain: empty).hasKeychain)
        XCTAssertFalse(try inspect(
            "absent", declared: nil,
            keychain: nil).hasKeychain)
    }

    /// Gate stage 63: duplicate Keychain.plist archive
    /// entries — an empty first copy must not hide a
    /// second copy's items (inspect read the first,
    /// staging drops every copy). Empty ADBK
    /// __private_info/__pasteboards__ omit nothing and
    /// must not read partial; excluded Library/Caches
    /// content inside a part is named at staging, an
    /// empty caches tree is not; plan warnings name
    /// skipped staged entries before commit.
    @MainActor
    func testStage63KeptEntryShapes() async throws {
        let harness = try AppToolboxHarness(
            name: "Stage63Kept")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        let emptyPlist = try PropertyListSerialization
            .data(
                fromPropertyList: [Any](),
                format: .xml, options: 0)
        let items = try PropertyListSerialization.data(
            fromPropertyList: [["item": "x"]],
            format: .xml, options: 0)
        let dupArchive = harness.root
            .appendingPathComponent("dup-keychain.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", info),
            entry("Keychain.plist", emptyPlist),
            entry("Keychain.plist", items),
        ]).write(to: dupArchive)
        XCTAssertTrue(
            try XCTUnwrap(
                harness.service.inspectBackup(
                    at: dupArchive).first).hasKeychain)

        // Empty ADBK private/pasteboard entries, folder
        // and archive forms.
        let binfo = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        let adbkDir = harness.root.appendingPathComponent(
            "empty.adbk", isDirectory: true)
        try fm.createDirectory(
            at: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Documents",
                isDirectory: true),
            withIntermediateDirectories: true)
        try binfo.write(
            to: adbkDir.appendingPathComponent(
                "Binfo.plist"))
        try Data("doc".utf8).write(
            to: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Documents/x.txt"))
        try Data().write(
            to: adbkDir.appendingPathComponent(
                "__private_info"))
        try fm.createDirectory(
            at: adbkDir.appendingPathComponent(
                "__pasteboards__", isDirectory: true),
            withIntermediateDirectories: true)
        let folderDescriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: adbkDir).first)
        XCTAssertFalse(folderDescriptor.hasKeychain)
        XCTAssertTrue(
            folderDescriptor.ignoredEntries.isEmpty,
            "\(folderDescriptor.ignoredEntries)")
        let adbkArchive = harness.root
            .appendingPathComponent("empty-archive.adbk")
        try ArchiveEngine.createZip(entries: [
            entry("Binfo.plist", binfo),
            entry(
                "\(harness.bundleID)/Documents/x.txt",
                Data("doc".utf8)),
            entry("__private_info", Data()),
            entry("__pasteboards__/empty.txt", Data()),
        ]).write(to: adbkArchive)
        let archiveDescriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: adbkArchive).first)
        XCTAssertFalse(archiveDescriptor.hasKeychain)
        XCTAssertTrue(
            archiveDescriptor.ignoredEntries.isEmpty,
            "\(archiveDescriptor.ignoredEntries)")

        // Excluded caches content named at staging;
        // empty caches file is zero content.
        func stageIT2(
            _ name: String, cacheData: Data
        ) throws -> StagedBackupPayload {
            let dir = harness.root.appendingPathComponent(
                name, isDirectory: true)
            try fm.createDirectory(
                at: dir, withIntermediateDirectories: true)
            try info.write(
                to: dir.appendingPathComponent(
                    "Info.plist"))
            let payload = Data("restored".utf8)
            try ArchiveEngine.createTarGzip(entries: [
                entry("Documents/x.txt", payload),
                entry("Library/y.bin", payload),
                entry("Library/Caches/blob.bin", cacheData),
            ]).write(
                to: dir.appendingPathComponent(
                    "Data.tar.gz"))
            let descriptor = try XCTUnwrap(
                harness.service.inspectBackup(
                    at: dir).first)
            let receipt = try harness.service
                .stageImport(
                    descriptor: descriptor,
                    targetInstance: nil)
            defer {
                harness.service
                    .discardStagedImport(receipt)
            }
            return receipt.staged
        }
        XCTAssertTrue(
            try stageIT2(
                "caches", cacheData: Data("blob".utf8))
                .warnings.contains {
                    $0.contains("Library/Caches")
                })
        XCTAssertTrue(
            try stageIT2("empty-caches", cacheData: Data())
                .warnings.isEmpty)

        // Plan warnings name skipped staged entries.
        let planDir = harness.root.appendingPathComponent(
            "plan-skip", isDirectory: true)
        try fm.createDirectory(
            at: planDir, withIntermediateDirectories: true)
        try info.write(
            to: planDir.appendingPathComponent(
                "Info.plist"))
        let payload = Data("restored".utf8)
        try ArchiveEngine.createTarGzip(entries: [
            entry("Documents/x.txt", payload),
            entry("Library/y.bin", payload),
            ArchiveEntry(
                rawName: "Documents/link",
                kind: .symlink(target: "x.txt"),
                size: 0, permissions: 0o777),
        ]).write(
            to: planDir.appendingPathComponent(
                "Data.tar.gz"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver
                .resolveAllInstances().first)
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: planDir, target: instance))
        await harness.service.releaseSession(session)
        XCTAssertTrue(
            plan.warnings.contains {
                $0.contains("skipped")
            }, "\(plan.warnings)")
    }

    /// Gate stage 64: duplicate Keychain.plist copies
    /// are kind-aware — an empty first copy must not
    /// hide a symlink copy (no data to select), and a
    /// directory-only Keychain.plist (empty tree, in
    /// archive and folder forms) omits nothing. An
    /// excluded symlink in an unpacked ADBK folder is
    /// counted skipped, like the archive form, instead
    /// of verifying complete unnamed.
    @MainActor
    func testStage64KeychainKindsAndExcludedLink()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "Stage64Keychain")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        let emptyPlist = try PropertyListSerialization
            .data(
                fromPropertyList: [Any](),
                format: .xml, options: 0)

        // Empty copy + symlink copy: the symlink is
        // omitted content, not hidden by the empty one.
        let linkArchive = harness.root
            .appendingPathComponent("link-keychain.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", info),
            entry("Keychain.plist", emptyPlist),
            ArchiveEntry(
                rawName: "Keychain.plist",
                kind: .symlink(target: "elsewhere.plist"),
                size: 0, permissions: 0o777),
        ]).write(to: linkArchive)
        XCTAssertTrue(
            try XCTUnwrap(
                harness.service.inspectBackup(
                    at: linkArchive).first).hasKeychain)

        // Directory-only Keychain.plist archive entry:
        // empty tree, zero items, no omission.
        let dirArchive = harness.root
            .appendingPathComponent("dir-keychain.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", info),
            ArchiveEntry(
                rawName: "Keychain.plist",
                kind: .directory,
                size: 0, permissions: 0o755),
            entry("Keychain.plist", emptyPlist),
        ]).write(to: dirArchive)
        XCTAssertFalse(
            try XCTUnwrap(
                harness.service.inspectBackup(
                    at: dirArchive).first).hasKeychain)

        // Folder form: empty Keychain.plist directory.
        let it2Dir = harness.root.appendingPathComponent(
            "it2-empty-keychain-dir", isDirectory: true)
        try fm.createDirectory(
            at: it2Dir.appendingPathComponent(
                "Keychain.plist", isDirectory: true),
            withIntermediateDirectories: true)
        try info.write(
            to: it2Dir.appendingPathComponent(
                "Info.plist"))
        XCTAssertFalse(
            try XCTUnwrap(
                harness.service.inspectBackup(
                    at: it2Dir).first).hasKeychain)

        // Unpacked ADBK: Library/Caches holding only a
        // symlink stages with the link counted skipped.
        let binfo = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        let adbkDir = harness.root.appendingPathComponent(
            "link-caches.adbk", isDirectory: true)
        try fm.createDirectory(
            at: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Library/Caches",
                isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Documents",
                isDirectory: true),
            withIntermediateDirectories: true)
        try binfo.write(
            to: adbkDir.appendingPathComponent(
                "Binfo.plist"))
        try Data("doc".utf8).write(
            to: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Documents/x.txt"))
        try fm.createSymbolicLink(
            at: adbkDir.appendingPathComponent(
                "\(harness.bundleID)/Library/Caches/link"),
            withDestinationURL: adbkDir
                .appendingPathComponent(
                    "\(harness.bundleID)/Documents/x.txt"))
        let descriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: adbkDir).first)
        let receipt = try harness.service.stageImport(
            descriptor: descriptor,
            targetInstance: nil)
        defer {
            harness.service.discardStagedImport(receipt)
        }
        XCTAssertEqual(
            receipt.staged.skippedSymlinks, 1,
            "\(receipt.staged.warnings)")
    }

    /// Gate stage 65: a special file inside a generic
    /// folder backup's part is counted skipped at
    /// staging (the archive form already counted it),
    /// not dropped behind a verified verdict; a
    /// Keychain.plist tree whose only child is an empty
    /// collection omits nothing in archive and folder
    /// forms, while a child carrying items counts once
    /// via the keychain verdict, never also ignored.
    @MainActor
    func testStage65FolderSpecialAndKeychainTree()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "Stage65Special")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let emptyPlist = try PropertyListSerialization
            .data(
                fromPropertyList: [Any](),
                format: .xml, options: 0)
        let itemsPlist = try PropertyListSerialization
            .data(
                fromPropertyList: ["item"],
                format: .xml, options: 0)
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let info = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)

        // Generic folder: FIFO inside Documents counts.
        let genericDir = harness.root
            .appendingPathComponent(
                harness.bundleID, isDirectory: true)
        try fm.createDirectory(
            at: genericDir.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("doc".utf8).write(
            to: genericDir.appendingPathComponent(
                "Documents/x.txt"))
        XCTAssertEqual(
            mkfifo(
                genericDir.appendingPathComponent(
                    "Documents/pipe").path, 0o644), 0)
        let genericDescriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: genericDir).first)
        let receipt = try harness.service.stageImport(
            descriptor: genericDescriptor,
            targetInstance: nil)
        defer {
            harness.service.discardStagedImport(receipt)
        }
        XCTAssertEqual(
            receipt.staged.skippedSymlinks, 1,
            "\(receipt.staged.warnings)")

        // Archive Keychain.plist tree, empty child only.
        let emptyTree = harness.root
            .appendingPathComponent("empty-tree.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", info),
            entry("Keychain.plist/empty.plist",
                  emptyPlist),
        ]).write(to: emptyTree)
        let emptyDescriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: emptyTree).first)
        XCTAssertFalse(emptyDescriptor.hasKeychain)
        XCTAssertTrue(
            emptyDescriptor.ignoredEntries.isEmpty,
            "\(emptyDescriptor.ignoredEntries)")

        // Archive Keychain.plist tree carrying items:
        // keychain verdict once, not also ignored.
        let itemsTree = harness.root
            .appendingPathComponent("items-tree.zip")
        try ArchiveEngine.createZip(entries: [
            entry("Info.plist", info),
            entry("Keychain.plist/items.plist",
                  itemsPlist),
        ]).write(to: itemsTree)
        let itemsDescriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: itemsTree).first)
        XCTAssertTrue(itemsDescriptor.hasKeychain)
        XCTAssertTrue(
            itemsDescriptor.ignoredEntries.isEmpty,
            "\(itemsDescriptor.ignoredEntries)")

        // Folder Keychain.plist tree, empty child only.
        let it2Dir = harness.root.appendingPathComponent(
            "it2-keychain-tree", isDirectory: true)
        try fm.createDirectory(
            at: it2Dir.appendingPathComponent(
                "Keychain.plist", isDirectory: true),
            withIntermediateDirectories: true)
        try info.write(
            to: it2Dir.appendingPathComponent(
                "Info.plist"))
        try emptyPlist.write(
            to: it2Dir.appendingPathComponent(
                "Keychain.plist/empty.plist"))
        XCTAssertFalse(
            try XCTUnwrap(
                harness.service.inspectBackup(
                    at: it2Dir).first).hasKeychain)
    }

    /// Gate stage 66: creating a native backup over a
    /// live special file succeeds (safety backups must
    /// not be blocked by runtime artifacts) but the
    /// manifest records the omission, history and
    /// inspect name it, and a clean create records none.
    @MainActor
    func testStage66CreateBackupRecordsSkippedSpecial()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "Stage66CreateSpecial")
        defer { harness.cleanup() }
        let fifo = harness.containerURL
            .appendingPathComponent("Documents/pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o644), 0)
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let receipt = try await harness.service.createBackup(
            session: session, instance: instance,
            reason: nil, note: nil,
            tolerateChangingSource: false)
        XCTAssertEqual(
            receipt.manifest.skippedSpecialFiles, 1)
        let history = try harness.service.backupHistory(
            session: session, instance: instance)
        XCTAssertEqual(
            history.records.first?.manifest
                .skippedSpecialFiles, 1)
        let descriptor = try XCTUnwrap(
            harness.service.inspectBackup(
                at: receipt.backupURL).first)
        XCTAssertEqual(
            descriptor.ignoredEntries.filter {
                $0.contains("special file")
            }.count, 1,
            "\(descriptor.ignoredEntries)")
        let staged = try harness.service.stageImport(
            descriptor: descriptor, targetInstance: nil)
        defer {
            harness.service.discardStagedImport(staged)
        }
        XCTAssertFalse(
            staged.staged.warnings.contains {
                $0.contains("special file")
            },
            "named once via descriptor: \(staged.staged.warnings)")
        try FileManager.default.removeItem(at: fifo)
        let clean = try await harness.service.createBackup(
            session: session, instance: instance,
            reason: nil, note: nil,
            tolerateChangingSource: false)
        await harness.service.releaseSession(session)
        XCTAssertNil(clean.manifest.skippedSpecialFiles)
    }

    /// Gate stage 67: specials omitted from the raw
    /// group safety copy ride the journal, so recovery
    /// after a crash names them instead of reporting a
    /// clean recovery over their loss (the group copy
    /// has no manifest to read the count from).
    @MainActor
    func testStage67RecoveryNamesGroupSafetySpecial()
        async throws
    {
        struct CrashHook: AppRestoreFaultHook {
            func shouldInterrupt(
                at stage: AppRestoreFaultStage
            ) async throws {
                if stage
                    == .afterFirstPartRestoredBeforeCommit {
                    throw AppRestoreSimulatedCrash(
                        stage: stage)
                }
            }
        }
        let harness = try AppToolboxHarness(
            name: "Stage67GroupSafetySpecial")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP",
            isDirectory: true)
        try fm.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.fixture",
            at: groupURL)
        XCTAssertEqual(
            mkfifo(
                groupURL.appendingPathComponent("pipe").path,
                0o644),
            0)
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await session.restorePlanner
            .planRestore(backupURL: dir, target: instance)
        XCTAssertEqual(
            plan.groupsToRestore,
            ["group.com.example.fixture"])
        do {
            _ = try await session.restorePlanner
                .executeRestore(
                    plan: plan, faultHook: CrashHook())
            XCTFail("simulated crash must throw")
        } catch is AppRestoreSimulatedCrash {
            // Journal and safety copies stay for recovery.
        }
        let recovery = try await harness.service
            .recoverInterruptedRestore(session: session)
        await harness.service.releaseSession(session)
        XCTAssertTrue(recovery.recovered, recovery.message)
        XCTAssertTrue(
            recovery.message.contains(
                "1 special file(s) omitted"),
            recovery.message)
    }

    /// Gate stage 68: the recovery total adds two
    /// persisted counts validated only as non-negative.
    /// A forged journal/manifest pair near Int.max
    /// trapped that addition and crashed every recovery
    /// attempt, leaving the journal active forever; the
    /// sum saturates and recovery proceeds.
    @MainActor
    func testStage68RecoverySaturatesForgedCounts()
        async throws
    {
        struct CrashHook: AppRestoreFaultHook {
            func shouldInterrupt(
                at stage: AppRestoreFaultStage
            ) async throws {
                if stage
                    == .afterFirstPartRestoredBeforeCommit {
                    throw AppRestoreSimulatedCrash(
                        stage: stage)
                }
            }
        }
        let harness = try AppToolboxHarness(
            name: "Stage68ForgedCounts")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP",
            isDirectory: true)
        try fm.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.fixture",
            at: groupURL)
        XCTAssertEqual(
            mkfifo(
                groupURL.appendingPathComponent("pipe").path,
                0o644),
            0)
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await session.restorePlanner
            .planRestore(backupURL: dir, target: instance)
        do {
            _ = try await session.restorePlanner
                .executeRestore(
                    plan: plan, faultHook: CrashHook())
            XCTFail("simulated crash must throw")
        } catch is AppRestoreSimulatedCrash {
            // Journal and safety copies stay for recovery.
        }
        // Forge both persisted counts: journal group count
        // at Int.max, safety manifest count at 1. Their
        // plain sum traps.
        let journalURL = harness.paths.journalDirectory
            .appendingPathComponent(
                "active-app-restore.json")
        var journal = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: journalURL))
                as? [String: Any])
        journal["groupSafetySkippedSpecialFiles"] = Int.max
        try JSONSerialization.data(
            withJSONObject: journal, options: [.sortedKeys])
            .write(to: journalURL, options: .atomic)
        let safetyPath = try XCTUnwrap(
            journal["safetyBackupPath"] as? String)
        let manifestURL = URL(
            fileURLWithPath: safetyPath)
            .appendingPathComponent("manifest.json")
        var manifest = try XCTUnwrap(
            JSONSerialization.jsonObject(
                with: Data(contentsOf: manifestURL))
                as? [String: Any])
        manifest["skippedSpecialFiles"] = 1
        try JSONSerialization.data(
            withJSONObject: manifest, options: [.sortedKeys])
            .write(to: manifestURL, options: .atomic)
        let recovery = try await harness.service
            .recoverInterruptedRestore(session: session)
        await harness.service.releaseSession(session)
        XCTAssertTrue(recovery.recovered, recovery.message)
        XCTAssertTrue(
            recovery.message.contains(
                "\(Int.max) special file(s) omitted"),
            recovery.message)
        XCTAssertTrue(recovery.journalCleared)
    }

    /// Gate stage 69: forged archive numeric fields
    /// (ZIP64 locator/extra offsets and sizes, TAR
    /// base-256 size/mode, PAX record length) trapped
    /// arithmetic/conversions on inspect of an untrusted
    /// backup instead of refusing honestly; the ZIP
    /// writer likewise trapped past its non-ZIP64 limits.
    func testStage69ForgedArchiveNumericsRefuseNotTrap()
        throws
    {
        let harness = try AppToolboxHarness(
            name: "Stage69ArchiveNumerics")
        defer { harness.cleanup() }
        func writeAndRead(
            _ data: Data, _ name: String
        ) throws -> [ArchiveEntry] {
            let url = harness.root
                .appendingPathComponent(name)
            try data.write(to: url)
            return try ArchiveEngine.readEntries(from: url)
        }
        func le16(_ v: UInt16) -> [UInt8] {
            [UInt8(v & 0xFF), UInt8(v >> 8)]
        }
        func le32(_ v: UInt32) -> [UInt8] {
            (0..<4).map { UInt8((v >> (8 * $0)) & 0xFF) }
        }
        func le64(_ v: UInt64) -> [UInt8] {
            (0..<8).map { UInt8((v >> (8 * $0)) & 0xFF) }
        }

        // ZIP64 locator offset past Int.max: ignored,
        // the plain EOCD still describes the archive.
        let plain = try ArchiveEngine.createZip(entries: [
            ArchiveEntry(
                rawName: "a.txt", kind: .regularFile,
                size: 2, permissions: 0o644,
                data: Data("hi".utf8))])
        var located = [UInt8](plain.dropLast(22))
        located += le32(0x0706_4B50) + le32(0)
            + le64(UInt64.max) + le32(1)
        located += [UInt8](plain.suffix(22))
        XCTAssertEqual(
            try writeAndRead(Data(located), "loc.zip").count,
            1)

        // ZIP64 extra: local offset / uncompressed size
        // at UInt64.max refuse, never trap.
        func zip64ExtraZip(
            uncompressed: UInt64, local: UInt64
        ) -> Data {
            let name = [UInt8]("a.txt".utf8)
            var out: [UInt8] = []
            out += le32(0x0403_4B50) + le16(45) + le16(0x800)
                + le16(0) + le16(0) + le16(0x21) + le32(0)
                + le32(2) + le32(0xFFFF_FFFF)
                + le16(UInt16(name.count)) + le16(0)
                + name + [UInt8]("hi".utf8)
            let cdOffset = out.count
            let extra = le16(0x0001) + le16(24)
                + le64(uncompressed) + le64(2) + le64(local)
            out += le32(0x0201_4B50) + le16((3 << 8) | 45)
                + le16(45) + le16(0x800) + le16(0)
                + le16(0) + le16(0x21) + le32(0)
                + le32(0xFFFF_FFFF) + le32(0xFFFF_FFFF)
                + le16(UInt16(name.count))
                + le16(UInt16(extra.count))
                + le16(0) + le16(0) + le16(0) + le32(0)
                + le32(0xFFFF_FFFF) + name + extra
            let cdSize = out.count - cdOffset
            out += le32(0x0605_4B50) + le16(0) + le16(0)
                + le16(1) + le16(1)
                + le32(UInt32(cdSize))
                + le32(UInt32(cdOffset)) + le16(0)
            return Data(out)
        }
        XCTAssertThrowsError(try writeAndRead(
            zip64ExtraZip(
                uncompressed: 2, local: UInt64.max),
            "local.zip"))
        XCTAssertThrowsError(try writeAndRead(
            zip64ExtraZip(
                uncompressed: UInt64.max, local: 0),
            "size.zip"))

        // TAR base-256 size/mode at the extremes.
        func fixTarChecksum(_ bytes: inout [UInt8]) {
            for i in 148..<156 { bytes[i] = 0x20 }
            let sum = bytes[0..<512].reduce(0) {
                $0 + Int($1)
            }
            let digits = Array(
                String(sum, radix: 8).utf8)
            for i in 148..<155 { bytes[i] = 0x30 }
            for (i, d) in digits.enumerated() {
                bytes[155 - digits.count + i] = d
            }
            bytes[155] = 0x20
        }
        let tar = try ArchiveEngine.createTar(entries: [
            ArchiveEntry(
                rawName: "a.txt", kind: .regularFile,
                size: 2, permissions: 0o644,
                data: Data("hi".utf8))])
        var forgedSize = [UInt8](tar)
        for i in 124..<136 { forgedSize[i] = 0xFF }
        fixTarChecksum(&forgedSize)
        XCTAssertThrowsError(try writeAndRead(
            Data(forgedSize), "size.tar"))
        var forgedMode = [UInt8](tar)
        for i in 100..<108 { forgedMode[i] = 0xFF }
        fixTarChecksum(&forgedMode)
        XCTAssertEqual(
            try writeAndRead(Data(forgedMode), "mode.tar")
                .count,
            1)

        // PAX record length shorter than its own prefix.
        var pax = [UInt8](try ArchiveEngine.createTar(
            entries: [
                ArchiveEntry(
                    rawName: "pax", kind: .regularFile,
                    size: 6, permissions: 0o644,
                    data: Data("1 a=b\n".utf8)),
                ArchiveEntry(
                    rawName: "a.txt", kind: .regularFile,
                    size: 2, permissions: 0o644,
                    data: Data("hi".utf8)),
            ]))
        pax[156] = UInt8(ascii: "x")
        fixTarChecksum(&pax)
        XCTAssertEqual(
            try writeAndRead(Data(pax), "pax.tar")
                .map(\.rawName),
            ["a.txt"])

        // Writer limits refuse honestly; skipped kinds
        // do not inflate the EOCD entry count.
        XCTAssertThrowsError(
            try ArchiveEngine.createZip(entries: (0...0xFFFF)
                .map {
                    ArchiveEntry(
                        rawName: "d\($0)/", kind: .directory,
                        size: 0, permissions: 0o755)
                }))
        XCTAssertThrowsError(
            try ArchiveEngine.createZip(entries: [
                ArchiveEntry(
                    rawName: String(
                        repeating: "a", count: 0x10000),
                    kind: .regularFile, size: 0,
                    permissions: 0o644, data: Data())]))
        let mixed = try ArchiveEngine.createZip(entries: [
            ArchiveEntry(
                rawName: "a.txt", kind: .regularFile,
                size: 2, permissions: 0o644,
                data: Data("hi".utf8)),
            ArchiveEntry(
                rawName: "sock", kind: .other,
                size: 0, permissions: 0o644),
        ])
        XCTAssertEqual(
            try writeAndRead(mixed, "mixed.zip").count, 1)

        // Cache totals wrap like their measure sums.
        let entry = CacheScanEntry(
            id: "x", kind: .appCacheAndTemp,
            instanceID: nil, bundleID: nil,
            displayName: "x", containerPath: nil,
            containerIdentity: nil, targetSnapshots: [],
            cacheLogicalBytes: UInt64.max,
            cacheAllocatedBytes: UInt64.max,
            tempLogicalBytes: 1, tempAllocatedBytes: 2,
            cacheKnown: true, tempKnown: true,
            limited: false, excluded: false,
            selectedByDefault: false)
        XCTAssertEqual(entry.totalLogicalBytes, 0)
        XCTAssertEqual(entry.totalAllocatedBytes, 1)
    }

    /// Gate stage 41: a stray folder named by bundle ID in
    /// the backup root is not a backup history could list,
    /// so hasBackup must stay false.
    @MainActor
    func testStrayBundleFolderIsNotHasBackup() async throws {
        let harness = try AppToolboxHarness(
            name: "StrayBundleFolder")
        defer { harness.cleanup() }
        try FileManager.default.createDirectory(
            at: harness.service.backupRootURL
                .appendingPathComponent(harness.bundleID),
            withIntermediateDirectories: true)
        let session = try await harness.service
            .makeAuthorizedSession()
        let snapshot = try await harness.service.loadCatalog(
            session: session, discover: true, force: true)
        await harness.service.releaseSession(session)
        let entry = try XCTUnwrap(snapshot.entries.first {
            $0.instance.bundleID == harness.bundleID
        })
        XCTAssertFalse(entry.hasBackup)
    }

    /// Gate stage 41: import exclusions fold case — an
    /// archive's "library/caches" is Library/Caches on APFS.
    func testImportExclusionFoldsCase() {
        XCTAssertTrue(BackupImporter
            .isExcludedImportRelativePath("library/caches/x"))
        XCTAssertTrue(BackupImporter
            .isExcludedImportRelativePath("LIBRARY/SplashBoard/x"))
        XCTAssertTrue(BackupImporter
            .isExcludedImportRelativePath("TMP/x"))
        XCTAssertFalse(BackupImporter
            .isExcludedImportRelativePath("Library/Preferences/x"))
    }

    /// Gate stage 42: a manifest that merely exists but
    /// does not validate (corrupt JSON) is dropped by
    /// history, so hasBackup must stay false.
    @MainActor
    func testCorruptManifestIsNotHasBackup() async throws {
        let harness = try AppToolboxHarness(
            name: "CorruptManifest")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let first = try await harness.service.loadCatalog(
            session: session, discover: true, force: true)
        let instance = try XCTUnwrap(first.entries.first {
            $0.instance.bundleID == harness.bundleID
        }).instance
        let isolated = BackupImporter
            .isolatedBackupDirectory(
                root: harness.service.backupRootURL,
                instance: instance)
        let child = isolated.appendingPathComponent(
            "backup-1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: child, withIntermediateDirectories: true)
        try Data("not json".utf8).write(
            to: child.appendingPathComponent("manifest.json"))
        let snapshot = try await harness.service.loadCatalog(
            session: session, discover: true, force: true)
        await harness.service.releaseSession(session)
        let entry = try XCTUnwrap(snapshot.entries.first {
            $0.instance.bundleID == harness.bundleID
        })
        XCTAssertFalse(entry.hasBackup)
    }

    /// Gate stage 42: instance IDs embed bundle/path case,
    /// so an excluded instance folds case like the bundle.
    func testExclusionInstanceIDFoldsCase() {
        let policy = CacheExclusionPolicy(
            excludedInstanceIDs: [
                "native:fixture:application:"
                    + "Com.Example.Fixture:/Containers/UUID-1"
            ])
        XCTAssertTrue(policy.isExcluded(
            bundleID: nil,
            instanceID: "native:fixture:application:"
                + "com.example.fixture:/containers/uuid-1",
            path: nil))
        XCTAssertFalse(policy.isExcluded(
            bundleID: nil,
            instanceID: "native:fixture:application:"
                + "com.example.other:/containers/uuid-1",
            path: nil))
    }

    /// Gate stage 42: a restore that throws before the
    /// journal lands (group target is a file, not a
    /// directory) must not orphan its safety backup in
    /// history.
    @MainActor
    func testPreJournalRestoreFailureLeavesNoSafetyBackup()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "PreJournalSafety")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let resolved = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let groupFile = harness.root
            .appendingPathComponent("group-target-file")
        try Data("x".utf8).write(to: groupFile)
        let target = AppInstance(
            deviceID: resolved.deviceID,
            bundleID: resolved.bundleID,
            displayName: resolved.displayName,
            origin: resolved.origin,
            containerKind: resolved.containerKind,
            dataContainerPath: resolved.dataContainerPath,
            bundlePath: resolved.bundlePath,
            appGroupPaths: [
                "group.com.example.fixture": groupFile.path
            ],
            extensionPaths: resolved.extensionPaths,
            dataIdentity: resolved.dataIdentity,
            metadataSource: resolved.metadataSource)
        let source = try harness.makeNativeBackupDirectory()
        let plan = AppRestorePlan(
            target: target,
            backupSourcePath: source.path,
            format: .osmiumNative,
            mergeSemantics: .preserveExtra,
            partsToRestore: ["Documents", "Library"],
            partsToPurge: [],
            protectedEntries: target.protectedEntryNames,
            groupsToRestore: ["group.com.example.fixture"])
        do {
            _ = try await harness.service.executeRestore(
                session: session, plan: plan)
            XCTFail("group target file must throw")
        } catch {
            // Expected: not a directory (stage 41).
        }
        let history = try harness.service.backupHistory(
            session: session, instance: target)
        await harness.service.releaseSession(session)
        XCTAssertTrue(history.records.isEmpty)
    }


    /// Gate stage 43: a persisted custom target whose
    /// instance ID differs only in case is the same
    /// container (stage 42 exclusion rule), not an unmatched
    /// target a completed scan silently skipped; the scoped
    /// rescan ID filter folds the same way.
    @MainActor
    func testCustomTargetInstanceIDFoldsCase() async throws {
        let harness = try AppToolboxHarness(
            name: "CustomInstanceCase")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let customDir = harness.containerURL
            .appendingPathComponent("Documents/CustomDir")
        try FileManager.default.createDirectory(
            at: customDir, withIntermediateDirectories: true)
        try Data(repeating: 7, count: 64).write(
            to: customDir.appendingPathComponent("blob.bin"))
        let target = CacheCustomTarget(
            bundleID: instance.bundleID,
            instanceID: instance.id.uppercased(),
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Documents/CustomDir")
        let report = CacheScanner().scan(
            instances: [instance], customTargets: [target])
        XCTAssertTrue(report.entries.contains {
            $0.kind == .customDirectory
        })
        let scoped = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [instance.id.uppercased()]))
        await harness.service.releaseSession(session)
        XCTAssertEqual(scoped.instances.count, 1)
    }

    /// Gate stage 43: a version-ledger failure after the
    /// backup moved to its final name must not orphan a
    /// backup the caller was told failed.
    @MainActor
    func testLedgerFailureLeavesNoBackup() async throws {
        struct FailingLedger: AppVersionLedgerProtocol {
            struct Boom: Error {}
            func storeBlob(_ data: Data) async throws
                -> BlobRecord { throw Boom() }
            func readBlob(digest: String) async throws
                -> Data { throw Boom() }
            func recordVersion(
                asset: Asset, relativePath: String,
                direction: VersionDirection, taskID: UUID,
                note: String?, entries: [VersionEntry],
                pinned: Bool
            ) async throws -> VersionRecord { throw Boom() }
            func latestVersion(for assetID: String) async throws
                -> VersionRecord? { throw Boom() }
            func versions(for assetID: String) async throws
                -> [VersionRecord] { throw Boom() }
        }
        let harness = try AppToolboxHarness(
            name: "LedgerOrphan")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        do {
            _ = try await BackupImporter().createNativeBackup(
                for: instance,
                in: harness.service.backupRootURL,
                resolver: session.resolver,
                versionLedger: FailingLedger())
            XCTFail("failing ledger must throw")
        } catch {
            // Expected.
        }
        let history = try harness.service.backupHistory(
            session: session, instance: instance)
        await harness.service.releaseSession(session)
        XCTAssertTrue(history.records.isEmpty)
    }

    /// Gate stage 43: a failed stage must not orphan its
    /// staging tree in the shared staging root.
    func testFailedStageLeavesNoStagingTree() throws {
        let harness = try AppToolboxHarness(
            name: "StageOrphan")
        defer { harness.cleanup() }
        let empty = harness.root
            .appendingPathComponent("empty-source")
        try FileManager.default.createDirectory(
            at: empty, withIntermediateDirectories: true)
        let descriptor = ImportedBackupDescriptor(
            format: .directory, sourcePath: empty.path,
            bundleID: harness.bundleID,
            declaredBundleIDs: [harness.bundleID],
            displayName: harness.bundleID,
            parts: ["Documents", "Library"])
        XCTAssertThrowsError(
            try BackupImporter().stageBackup(
                descriptor: descriptor,
                into: harness.service.stagingRootURL))
        let leftovers = (try? FileManager.default
            .contentsOfDirectory(
                atPath: harness.service.stagingRootURL.path))
            ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    /// Gate stage 43: a manifest naming a part whose
    /// directory is gone is not a backup (badge path
    /// included), and an oversized manifest is rejected
    /// instead of read whole.
    func testManifestMissingPartAndOversizedRejected() throws {
        let harness = try AppToolboxHarness(
            name: "ManifestBounds")
        defer { harness.cleanup() }
        let source = try harness.makeNativeBackupDirectory()
        try FileManager.default.removeItem(
            at: source.appendingPathComponent("Documents"))
        XCTAssertThrowsError(
            try BackupImporter().loadAndValidateNativeManifest(
                at: source,
                expectedBundleID: harness.bundleID,
                verifyContentHashes: false))
        let big = harness.root.appendingPathComponent("big")
        try FileManager.default.createDirectory(
            at: big.appendingPathComponent("Documents"),
            withIntermediateDirectories: true)
        try Data(repeating: 0x20, count: 4 * 1024 * 1024 + 1)
            .write(to: big.appendingPathComponent(
                "manifest.json"))
        XCTAssertThrowsError(
            try BackupImporter().loadAndValidateNativeManifest(
                at: big, expectedBundleID: harness.bundleID,
                verifyContentHashes: false))
    }

    /// Gate stage 43: an unmatched requested group fails
    /// planning instead of silently dropping, and a forged
    /// purge-under-preserveExtra plan fails execute before
    /// any safety backup exists.
    @MainActor
    func testRestorePlanGroupAndPurgeValidation() async throws {
        let harness = try AppToolboxHarness(
            name: "PlanValidation")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let source = try harness.makeNativeBackupDirectory()
        do {
            _ = try await harness.service.planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: source, target: instance,
                    includeGroups: ["group.com.example.absent"]))
            XCTFail("unmatched group must throw")
        } catch {
            // Expected.
        }
        let forged = AppRestorePlan(
            target: instance, backupSourcePath: source.path,
            format: .osmiumNative,
            mergeSemantics: .preserveExtra,
            partsToRestore: ["Documents"],
            partsToPurge: ["Library"],
            protectedEntries: instance.protectedEntryNames)
        do {
            _ = try await harness.service.executeRestore(
                session: session, plan: forged)
            XCTFail("purge under preserveExtra must throw")
        } catch {
            // Expected.
        }
        let history = try harness.service.backupHistory(
            session: session, instance: instance)
        await harness.service.releaseSession(session)
        XCTAssertTrue(history.records.isEmpty)
    }

    /// Gate stage 44: a group the backup does not carry
    /// fails plan (explicit) and execute (forged) before
    /// any safety backup or live mutation, instead of
    /// after parts were restored and rolled back.
    @MainActor
    func testRestoreGroupNotInBackupRejectedEarly()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "GroupNotInBackup")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let source = try harness.makeNativeBackupDirectory()
        // Target carries the group path; backup does not.
        let target = AppInstance(
            deviceID: instance.deviceID,
            bundleID: instance.bundleID,
            displayName: instance.displayName,
            origin: instance.origin,
            containerKind: instance.containerKind,
            dataContainerPath: instance.dataContainerPath,
            bundlePath: instance.bundlePath,
            appGroupPaths: [
                "group.com.example.fixture":
                    harness.root.path
            ],
            extensionPaths: instance.extensionPaths,
            dataIdentity: instance.dataIdentity,
            metadataSource: instance.metadataSource)
        do {
            _ = try await harness.service.planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: source, target: target,
                    includeGroups: [
                        "group.com.example.fixture"
                    ]))
            XCTFail("group not in backup must throw at plan")
        } catch {
            // Expected.
        }
        let forged = AppRestorePlan(
            target: target, backupSourcePath: source.path,
            format: .osmiumNative,
            mergeSemantics: .preserveExtra,
            partsToRestore: ["Documents", "Library"],
            partsToPurge: [],
            protectedEntries: [],
            groupsToRestore: ["group.com.example.fixture"])
        do {
            _ = try await harness.service.executeRestore(
                session: session, plan: forged)
            XCTFail("forged group must throw at execute")
        } catch {
            // Expected.
        }
        let history = try harness.service.backupHistory(
            session: session, instance: target)
        await harness.service.releaseSession(session)
        XCTAssertTrue(history.records.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL
                .appendingPathComponent("Documents/keep.txt")
                .path))
    }

    /// Gate stage 44: a failed source pick clears the
    /// previous staged tree instead of leaving it
    /// exportable under the failed selection.
    @MainActor
    func testFailedChooseSourceClearsStaged() async throws {
        let harness = try AppToolboxHarness(
            name: "ChooseSourceStale", withProvider: false)
        defer { harness.cleanup() }
        let model = DataBackupViewModel(
            service: harness.service)
        let source = try harness.makeNativeBackupDirectory()
        await model.chooseSource(source)
        await model.stageCurrentImport()
        XCTAssertNotNil(model.staged)
        XCTAssertEqual(
            model.staged?.staged.restoredParts,
            ["Documents", "Library"])
        let bad = harness.root.appendingPathComponent(
            "not-a-backup", isDirectory: true)
        try FileManager.default.createDirectory(
            at: bad, withIntermediateDirectories: true)
        await model.chooseSource(bad)
        XCTAssertNil(model.staged)
        XCTAssertNil(model.plan)
        XCTAssertNil(model.draft.sourceURL)
        XCTAssertNotNil(model.errorMessage)
    }

    /// Gate stage 44: export refuses a special file
    /// instead of producing a reread-verified archive
    /// silently missing it.
    func testExportSpecialFileRejected() throws {
        let harness = try AppToolboxHarness(
            name: "ExportSpecial", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "export-src", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(
            to: dir.appendingPathComponent("a.txt"))
        let fifo = dir.appendingPathComponent("pipe")
        XCTAssertEqual(mkfifo(fifo.path, 0o644), 0)
        XCTAssertThrowsError(
            try harness.service.exportArchive(
                from: dir, format: .zip,
                suggestedName: "fixture"))
    }

    /// Gate stage 44: oversized Info.plist in a picked
    /// folder is not read whole during inspect.
    func testInspectOversizedInfoPlistRejected() throws {
        let harness = try AppToolboxHarness(
            name: "InspectBounds", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "com.example.fixture", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try Data(repeating: 0x20, count: 4 * 1024 * 1024 + 1)
            .write(to: dir.appendingPathComponent(
                "Info.plist"))
        // Falls through to generic detection, which finds
        // no parts/bundle and throws — never a descriptor
        // built from an unbounded read.
        XCTAssertThrowsError(
            try harness.service.inspectBackup(at: dir))
    }

    /// Gate stage 45/46: IconTweak2 Info.plist groups are
    /// path components at stage time — a traversal group
    /// never reaches a path join. Stage 46 carries it in
    /// the descriptor (so the plan names it dropped and
    /// the restore reads partial) instead of dropping it
    /// at inspect and verifying without it.
    func testIconTweak2TraversalGroupRejected() throws {
        let harness = try AppToolboxHarness(
            name: "GroupTraversal", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "it2", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "id": harness.bundleID,
            "groups": [
                "../../evil",
                "group.com.example.fixture",
                "GROUP.COM.EXAMPLE.FIXTURE"
            ]
        ]
        let data = try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
        try data.write(
            to: dir.appendingPathComponent("Info.plist"))
        let descriptors = try harness.service
            .inspectBackup(at: dir)
        XCTAssertEqual(
            descriptors.first?.groups,
            ["../../evil", "group.com.example.fixture"])
        // A forged descriptor carrying only the traversal
        // group stages the data archive and no group, and
        // writes nothing outside the staging tree.
        let payload = Data("restored".utf8)
        let archive = try ArchiveEngine.createTarGzip(
            entries: [ArchiveEntry(
                rawName: "Documents/restored.txt",
                kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload)])
        try archive.write(
            to: dir.appendingPathComponent("Data.tar.gz"))
        let forged = ImportedBackupDescriptor(
            format: .iconTweak2Folder, sourcePath: dir.path,
            bundleID: harness.bundleID,
            displayName: harness.bundleID,
            groups: ["../../evil"],
            parts: ["Documents", "Library"])
        let staged = try BackupImporter().stageBackup(
            descriptor: forged,
            into: harness.service.stagingRootURL)
        defer {
            try? FileManager.default.removeItem(
                at: staged.stagingRootURL)
        }
        XCTAssertEqual(staged.restoredParts, ["Documents"])
        XCTAssertTrue(staged.groupStagingRoots.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: harness.root
                .appendingPathComponent("evil").path))
    }

    /// Gate stage 45: an unpacked ADBK pref-only group
    /// is listed as a group (as the archive inspector
    /// already did), so its staged prefs actually plan
    /// a group restore instead of verifying without it.
    @MainActor
    func testADBKFolderPrefOnlyGroupListed() async throws {
        let harness = try AppToolboxHarness(
            name: "ADBKPrefGroup", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(
            at: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents",
                isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: dir.appendingPathComponent(
                "___groups___", isDirectory: true),
            withIntermediateDirectories: true)
        let binfo: [String: Any] = ["id": harness.bundleID]
        try PropertyListSerialization.data(
            fromPropertyList: binfo, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        // Stage 46: the top-level pref stages into
        // Library/Preferences, so Library is a planned
        // part (archive inspector already counted it).
        try Data("top-pref".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID).plist"))
        let descriptors = try harness.service
            .inspectBackup(at: dir)
        XCTAssertEqual(
            descriptors.first?.groups,
            ["group.com.example.fixture"])
        XCTAssertEqual(
            descriptors.first?.parts,
            ["Documents", "Library"])
        // Exporting the staged tree (data root only) must
        // read partial, naming the omitted group.
        let model = DataBackupViewModel(
            service: harness.service)
        await model.chooseSource(dir)
        await model.stageCurrentImport()
        XCTAssertNotNil(model.staged)
        XCTAssertEqual(
            model.staged?.staged.restoredParts,
            ["Documents", "Library"])
        await model.exportStagedArchive(format: .zip)
        guard case .partial = model.outcome else {
            XCTFail("export with staged groups must be partial, got \(String(describing: model.outcome))")
            return
        }
    }

    /// Gate stage 45: a version-ledger failure after the
    /// restore journal committed is a warning, not a
    /// rollback over a committed journal.
    @MainActor
    func testPostCommitLedgerFailureDoesNotRollBack()
        async throws
    {
        struct CommitFailingLedger: AppVersionLedgerProtocol {
            struct Boom: Error {}
            func storeBlob(_ data: Data) async throws
                -> BlobRecord {
                BlobRecord(digest: "x", bytes: 0)
            }
            func readBlob(digest: String) async throws
                -> Data { Data() }
            func recordVersion(
                asset: Asset, relativePath: String,
                direction: VersionDirection, taskID: UUID,
                note: String?, entries: [VersionEntry],
                pinned: Bool
            ) async throws -> VersionRecord {
                if direction == .restoreCommit {
                    throw Boom()
                }
                return VersionRecord(
                    assetID: asset.id,
                    relativePath: relativePath,
                    manifestHash: "x", direction: direction,
                    existed: true, contentDigest: nil,
                    bytes: 0, taskID: taskID, note: note)
            }
            func latestVersion(for assetID: String) async throws
                -> VersionRecord? { nil }
            func versions(for assetID: String) async throws
                -> [VersionRecord] { [] }
        }
        let harness = try AppToolboxHarness(
            name: "PostCommitLedger")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let source = try harness.makeNativeBackupDirectory()
        let planner = RestorePlanner(
            resolver: session.resolver,
            journalStore: FileAppRestoreJournalStore(
                directoryURL: harness.root),
            backupRootURL: harness.service.backupRootURL,
            stagingParentURL: harness.service.stagingRootURL,
            versionLedger: CommitFailingLedger())
        let plan = try await planner.planRestore(
            backupURL: source, target: instance)
        let result = try await planner.executeRestore(
            plan: plan)
        await harness.service.releaseSession(session)
        XCTAssertFalse(result.rolledBack)
        XCTAssertTrue(result.journalCleared)
        XCTAssertTrue(result.warnings.contains {
            $0.contains("version record failed")
        })
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL
                .appendingPathComponent(
                    "Documents/restored.txt").path))
    }

    /// Gate stage 45: a live special file is an extra
    /// in the listing diff, not invisible to the
    /// exact-restore verdict.
    func testCompareListingNamesSpecialExtra() throws {
        let harness = try AppToolboxHarness(
            name: "ListingSpecial", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "live", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        XCTAssertEqual(
            mkfifo(
                dir.appendingPathComponent("pipe").path,
                0o644), 0)
        let diff = try TreeSignatureEngine
            .compareBackupListing(
                [:], withLiveTree: dir.path)
        XCTAssertEqual(diff.removed, ["pipe"])
    }

    /// Gate stage 46: a symlinked subdirectory in the
    /// destination tree is replaced by the real directory
    /// the source carries, never written through; a
    /// symlinked purge root is refused, and a missing
    /// purge root is already empty.
    func testCopyAndPurgeRefuseDestinationSymlink() throws {
        let harness = try AppToolboxHarness(
            name: "DestSymlink", withProvider: false)
        defer { harness.cleanup() }
        let fm = FileManager.default
        let src = harness.root.appendingPathComponent(
            "src", isDirectory: true)
        let dst = harness.root.appendingPathComponent(
            "dst", isDirectory: true)
        let outside = harness.root.appendingPathComponent(
            "outside", isDirectory: true)
        for dir in [src, dst, outside] {
            try fm.createDirectory(
                at: dir, withIntermediateDirectories: true)
        }
        try fm.createDirectory(
            at: src.appendingPathComponent(
                "Preferences", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("new".utf8).write(
            to: src.appendingPathComponent(
                "Preferences/a.plist"))
        try Data("keep".utf8).write(
            to: outside.appendingPathComponent("a.plist"))
        try fm.createSymbolicLink(
            at: dst.appendingPathComponent("Preferences"),
            withDestinationURL: outside)
        try SafeTreeOperations.copyDirectoryContents(
            from: src.path, to: dst.path)
        XCTAssertEqual(
            try Data(contentsOf: outside.appendingPathComponent(
                "a.plist")),
            Data("keep".utf8),
            "copy must not write through the symlink")
        XCTAssertEqual(
            try Data(contentsOf: dst.appendingPathComponent(
                "Preferences/a.plist")),
            Data("new".utf8))
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(
            atPath: dst.appendingPathComponent(
                "Preferences").path, isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)

        let linkRoot = harness.root.appendingPathComponent(
            "link-root")
        try fm.createSymbolicLink(
            at: linkRoot, withDestinationURL: outside)
        XCTAssertThrowsError(
            try SafeTreeOperations.purgeDirectoryContents(
                at: linkRoot.path))
        XCTAssertTrue(fm.fileExists(
            atPath: outside.appendingPathComponent(
                "a.plist").path),
            "purge must not empty the symlink target")
        let missing = try SafeTreeOperations
            .purgeDirectoryContents(
                at: harness.root.appendingPathComponent(
                    "missing").path)
        XCTAssertEqual(missing.deletedItems, 0)
        XCTAssertTrue(missing.failedPaths.isEmpty)
    }

    /// Gate stage 46/47: listing diff folds case (APFS),
    /// so a case-variant recorded key is the same live
    /// item, not backup-only plus live-extra — including
    /// the per-item digest, which hashes the recorded
    /// spelling. Stage 46 hashed the live spelling, so a
    /// backup recorded as "Preferences" against a live
    /// "preferences" read modified. A folded-duplicate
    /// recorded key over a live special is unreadable,
    /// not modified.
    func testCompareListingFoldsCase() throws {
        let harness = try AppToolboxHarness(
            name: "ListingFold", withProvider: false)
        defer { harness.cleanup() }
        let fm = FileManager.default
        let backup = harness.root.appendingPathComponent(
            "backup", isDirectory: true)
        let live = harness.root.appendingPathComponent(
            "live", isDirectory: true)
        try fm.createDirectory(
            at: backup.appendingPathComponent(
                "Preferences", isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: live.appendingPathComponent(
                "preferences", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("pref".utf8).write(
            to: backup.appendingPathComponent(
                "Preferences/a.plist"))
        try Data("pref".utf8).write(
            to: live.appendingPathComponent(
                "preferences/a.plist"))
        let sig = try TreeSignatureEngine
            .treeContentSignature(
                at: backup.path, recordListing: true)
        let diff = try TreeSignatureEngine
            .compareBackupListing(
                sig.listing, withLiveTree: live.path)
        XCTAssertTrue(diff.added.isEmpty, "\(diff)")
        XCTAssertTrue(diff.modified.isEmpty, "\(diff)")
        XCTAssertTrue(diff.removed.isEmpty, "\(diff)")
        XCTAssertTrue(diff.unreadable.isEmpty, "\(diff)")

        XCTAssertEqual(
            mkfifo(
                live.appendingPathComponent("pipe").path,
                0o644), 0)
        let ambiguous = try TreeSignatureEngine
            .compareBackupListing(
                ["Pipe": "f x", "PIPE": "f y"],
                withLiveTree: live.path)
        XCTAssertEqual(ambiguous.unreadable, ["pipe"])
        XCTAssertFalse(ambiguous.modified.contains("pipe"))
    }

    /// Gate stage 47: standard-subdirectory creation
    /// replaces a symlinked component instead of creating
    /// the directory in its target outside the container.
    func testStandardSubdirectoryReplacesSymlink() throws {
        let harness = try AppToolboxHarness(
            name: "StandardSymlink", withProvider: false)
        defer { harness.cleanup() }
        let fm = FileManager.default
        let root = harness.root.appendingPathComponent(
            "container", isDirectory: true)
        let outside = harness.root.appendingPathComponent(
            "outside-prefs")
        try fm.createDirectory(
            at: root.appendingPathComponent(
                "Library", isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: root.appendingPathComponent(
                "Library/Preferences"),
            withDestinationURL: outside)
        try SafeTreeOperations.ensureStandardSubdirectory(
            rootPath: root.path,
            relativePath: "Library/Preferences")
        XCTAssertFalse(fm.fileExists(atPath: outside.path),
                       "must not create through the symlink")
        var isDir: ObjCBool = false
        XCTAssertTrue(fm.fileExists(
            atPath: root.appendingPathComponent(
                "Library/Preferences").path,
            isDirectory: &isDir))
        XCTAssertTrue(isDir.boolValue)
        let link = harness.root.appendingPathComponent("link")
        try fm.createSymbolicLink(
            at: link, withDestinationURL: root)
        XCTAssertThrowsError(
            try SafeTreeOperations.ensureDestinationRoot(
                atPath: link.path))
    }

    /// Gate stage 47: export reads partial when a
    /// declared part never staged or keychain items are
    /// omitted, not only for groups/skipped entries.
    @MainActor
    func testExportMissingPartAndKeychainIsPartial()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ExportMissingPart", withProvider: false)
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "it2", isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "id": harness.bundleID, "keychain": true
        ]
        try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Info.plist"))
        try PropertyListSerialization.data(
            fromPropertyList: [["item": "x"]],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Keychain.plist"))
        let payload = Data("restored".utf8)
        try ArchiveEngine.createTarGzip(entries: [
            ArchiveEntry(
                rawName: "Documents/restored.txt",
                kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload)
        ]).write(to: dir.appendingPathComponent(
            "Data.tar.gz"))
        let model = DataBackupViewModel(
            service: harness.service)
        await model.chooseSource(dir)
        await model.stageCurrentImport()
        XCTAssertEqual(
            model.staged?.staged.restoredParts,
            ["Documents"])
        await model.exportStagedArchive(format: .zip)
        guard case .partial(let message) = model.outcome
        else {
            XCTFail("export omitting Library/keychain must be partial, got \(String(describing: model.outcome))")
            return
        }
        XCTAssertTrue(message.contains("Library"), message)
    }

    /// Gate stage 47: a group target path outside the
    /// discovery roots is refused at plan, before any
    /// purge/copy could reach it.
    @MainActor
    func testForgedGroupTargetOutsideRootsRejected()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedGroupTarget")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let outside = harness.root.appendingPathComponent(
            "outside-group", isDirectory: true)
        try fm.createDirectory(
            at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(
            to: outside.appendingPathComponent("keep.txt"))
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let target = AppInstance(
            deviceID: instance.deviceID,
            bundleID: instance.bundleID,
            displayName: instance.displayName,
            origin: instance.origin,
            containerKind: instance.containerKind,
            dataContainerPath: instance.dataContainerPath,
            bundlePath: instance.bundlePath,
            appGroupPaths: [
                "group.com.example.fixture": outside.path
            ],
            extensionPaths: instance.extensionPaths,
            dataIdentity: instance.dataIdentity,
            metadataSource: instance.metadataSource)
        do {
            _ = try await harness.service.planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: dir, target: target))
            XCTFail("forged group target must throw at plan")
        } catch {
            // Expected.
        }
        await harness.service.releaseSession(session)
        XCTAssertTrue(fm.fileExists(
            atPath: outside.appendingPathComponent(
                "keep.txt").path))
    }

    /// Gate stage 47: restore warnings (keychain not
    /// restored) surface in the outcome as partial
    /// instead of a verified verdict hiding them.
    @MainActor
    func testRestoreWarningsSurfaceAsPartial()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "RestoreWarnings")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "it2", isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "id": harness.bundleID, "keychain": true
        ]
        try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Info.plist"))
        try PropertyListSerialization.data(
            fromPropertyList: [["item": "x"]],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Keychain.plist"))
        let payload = Data("restored".utf8)
        try ArchiveEngine.createTarGzip(entries: [
            ArchiveEntry(
                rawName: "Documents/restored.txt",
                kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload),
            ArchiveEntry(
                rawName: "Library/restored.bin",
                kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload)
        ]).write(to: dir.appendingPathComponent(
            "Data.tar.gz"))
        let model = DataBackupViewModel(
            service: harness.service)
        await model.loadInstances()
        let instance = try XCTUnwrap(model.instances.first)
        model.selectTarget(instance)
        model.setOperation(.restore)
        await model.chooseSource(dir)
        await model.planRestore()
        XCTAssertNotNil(model.plan, model.errorMessage ?? "")
        await model.apply()
        XCTAssertTrue(fm.fileExists(
            atPath: harness.containerURL.appendingPathComponent(
                "Documents/restored.txt").path))
        guard case .partial(let message) = model.outcome
        else {
            XCTFail("restore with warnings must be partial, got \(String(describing: model.outcome))")
            return
        }
        XCTAssertTrue(
            message.contains("Keychain"), message)
    }

    /// Gate stage 48: warnings and unverified groups are
    /// part of the receipt verdict itself — the intent path
    /// trusted isFullyVerified alone and reported a restore
    /// with warnings as verified.
    func testReceiptWarningsAndGroupsGateVerified() {
        func result(warnings: [String]) -> AppRestoreExecutionResult {
            AppRestoreExecutionResult(
                transactionID: UUID(),
                restoredParts: ["Documents"],
                purgedParts: [],
                restoredGroups: ["group.com.example.fixture"],
                safetyBackupPath: nil,
                safetyBackupKept: false,
                rolledBack: false,
                journalCleared: true,
                warnings: warnings)
        }
        let clean = AppRestoreExecutionReceipt(
            result: result(warnings: []),
            verifiedParts: ["Documents"],
            verifiedGroups: ["group.com.example.fixture"],
            postRestoreIdentityVerified: true,
            rereadComplete: true)
        XCTAssertTrue(clean.isFullyVerified)
        let warned = AppRestoreExecutionReceipt(
            result: result(warnings: ["Keychain not restored"]),
            verifiedParts: ["Documents"],
            verifiedGroups: ["group.com.example.fixture"],
            postRestoreIdentityVerified: true,
            rereadComplete: true)
        XCTAssertFalse(warned.isFullyVerified)
        let groupUnverified = AppRestoreExecutionReceipt(
            result: result(warnings: []),
            verifiedParts: ["Documents"],
            postRestoreIdentityVerified: true,
            rereadComplete: true)
        XCTAssertFalse(groupUnverified.isFullyVerified)
    }

    /// Gate stage 48: LiveContainer group bases derive from
    /// instance-record fields, so a forged host path must
    /// not anchor a group purge; a missing native group
    /// container must carry the UUID name discovery makes.
    @MainActor
    func testForgedLiveContainerGroupBaseRejected()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedLCGroupBase")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupRoot = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup", isDirectory: true)
        try fm.createDirectory(
            at: groupRoot, withIntermediateDirectories: true)
        let session = try await harness.service
            .makeAuthorizedSession()
        let resolver = session.resolver
        let gid = "group.com.example.fixture"
        func guest(host: String, shared: String?) -> AppInstance {
            AppInstance(
                bundleID: harness.bundleID,
                displayName: "Guest",
                origin: .liveContainer(
                    hostID: "com.example.livecontainer",
                    hostDataPath: host,
                    instanceName: "Guest",
                    instanceUUID: "GUEST-UUID",
                    sharedGroupRoot: shared,
                    isolateAppGroup: false),
                dataContainerPath: harness.containerURL.path)
        }
        // Forged host outside the discovery roots.
        let outside = harness.root.appendingPathComponent(
            "outside-host", isDirectory: true)
        let forgedTarget = outside.appendingPathComponent(
            "Documents/Data/AppGroup/\(gid)",
            isDirectory: true)
        try fm.createDirectory(
            at: forgedTarget, withIntermediateDirectories: true)
        XCTAssertFalse(resolver.isValidGroupTargetPath(
            forgedTarget.path, groupID: gid,
            for: guest(host: outside.path, shared: nil)))
        // Host container whose identifier is not the host.
        let hostTarget = harness.containerURL
            .appendingPathComponent(
                "Documents/Data/AppGroup/\(gid)",
                isDirectory: true)
        try fm.createDirectory(
            at: hostTarget, withIntermediateDirectories: true)
        XCTAssertFalse(resolver.isValidGroupTargetPath(
            hostTarget.path, groupID: gid,
            for: guest(
                host: harness.containerURL.path,
                shared: nil)))
        // Guest-local base under the validated guest stands.
        let guestTarget = harness.containerURL
            .appendingPathComponent(
                "LCAppGroup/\(gid)", isDirectory: true)
        try fm.createDirectory(
            at: guestTarget, withIntermediateDirectories: true)
        XCTAssertTrue(resolver.isValidGroupTargetPath(
            guestTarget.path, groupID: gid,
            for: guest(host: outside.path, shared: nil)))
        // Native missing group: arbitrary name refused,
        // UUID name accepted.
        let native = AppInstance(
            bundleID: harness.bundleID,
            displayName: "Fixture",
            origin: .native,
            dataContainerPath: harness.containerURL.path)
        XCTAssertFalse(resolver.isValidGroupTargetPath(
            groupRoot.appendingPathComponent("junk-dir").path,
            groupID: gid, for: native))
        XCTAssertTrue(resolver.isValidGroupTargetPath(
            groupRoot.appendingPathComponent(
                UUID().uuidString).path,
            groupID: gid, for: native))
        await harness.service.releaseSession(session)
    }

    /// Gate stage 48: importer-ignored entries are named
    /// in restore warnings, and a restored group is
    /// reread-verified like a part.
    @MainActor
    func testRestoreIgnoredEntriesWarnAndGroupVerified()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "RestoreIgnoredGroup")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP",
            isDirectory: true)
        try fm.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.fixture",
            at: groupURL)
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        try Data("paste".utf8).write(
            to: dir.appendingPathComponent("__pasteboards__"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: dir, target: instance))
        let receipt = try await harness.service
            .executeRestore(session: session, plan: plan)
        await harness.service.releaseSession(session)
        XCTAssertEqual(
            receipt.verifiedGroups,
            ["group.com.example.fixture"])
        XCTAssertTrue(
            receipt.result.warnings.contains {
                $0.contains("__pasteboards__")
            }, "\(receipt.result.warnings)")
        XCTAssertFalse(receipt.isFullyVerified)
        XCTAssertTrue(fm.fileExists(
            atPath: groupURL.appendingPathComponent(
                "Library/Preferences/group.com.example.fixture.plist")
                .path))
    }

    /// Gate stage 48: case-variant ADBK archive entries
    /// (marker, bundle folder, groups prefix, pref suffix)
    /// inspect and stage instead of silently vanishing.
    @MainActor
    func testCaseVariantADBKArchiveStages() async throws {
        let harness = try AppToolboxHarness(
            name: "CaseVariantADBK")
        defer { harness.cleanup() }
        let binfo = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let archive = harness.root.appendingPathComponent(
            "case.adbk")
        try ArchiveEngine.createZip(entries: [
            entry("binfo.plist", binfo),
            entry(
                "Com.Example.Fixture/Documents/restored.txt",
                Data("restored".utf8)),
            entry(
                "___GROUPS___/group.com.example.fixture.PLIST",
                Data("group-pref".utf8)),
            entry("__private_info", Data("secret".utf8))
        ]).write(to: archive)
        let descriptors = try harness.service
            .inspectBackup(at: archive)
        let descriptor = try XCTUnwrap(descriptors.first)
        XCTAssertEqual(descriptor.parts, ["Documents"])
        XCTAssertEqual(
            descriptor.groups,
            ["group.com.example.fixture"])
        XCTAssertTrue(descriptor.hasKeychain)
        XCTAssertEqual(
            descriptor.ignoredEntries, ["__private_info"])
        let receipt = try harness.service.stageImport(
            descriptor: descriptor, targetInstance: nil)
        defer {
            harness.service.discardStagedImport(receipt)
        }
        XCTAssertEqual(
            receipt.staged.restoredParts, ["Documents"])
        XCTAssertEqual(
            receipt.staged.groupStagingRoots.keys.sorted(),
            ["group.com.example.fixture"])
    }

    /// Gate stage 48: a backed-up file landing on a live
    /// directory is refused, never a recursive delete of
    /// the live subtree under preserveExtra.
    func testCopyFileOverDirectoryRefused() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "OsmiumCopyDir-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let src = root.appendingPathComponent(
            "src", isDirectory: true)
        let dst = root.appendingPathComponent(
            "dst", isDirectory: true)
        try fm.createDirectory(
            at: src, withIntermediateDirectories: true)
        try fm.createDirectory(
            at: dst.appendingPathComponent(
                "a.txt", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("file".utf8).write(
            to: src.appendingPathComponent("a.txt"))
        try Data("keep".utf8).write(
            to: dst.appendingPathComponent("a.txt/keep.txt"))
        XCTAssertThrowsError(
            try SafeTreeOperations.copyDirectoryContents(
                from: src.path, to: dst.path))
        XCTAssertTrue(fm.fileExists(
            atPath: dst.appendingPathComponent(
                "a.txt/keep.txt").path))
    }

    /// Gate stage 48: hardlink archive entries are counted
    /// as skipped, not omitted silently.
    func testArchiveHardlinkCountedSkipped() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "OsmiumHardlink-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(
            at: root, withIntermediateDirectories: true)
        let payload = Data("data".utf8)
        let archive = root.appendingPathComponent("a.tar")
        try ArchiveEngine.createTar(entries: [
            ArchiveEntry(
                rawName: "file.txt", kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload),
            ArchiveEntry(
                rawName: "link.txt",
                kind: .hardlink(target: "file.txt"),
                size: 0, permissions: 0o644, data: nil)
        ]).write(to: archive)
        let dest = root.appendingPathComponent(
            "out", isDirectory: true)
        try fm.createDirectory(
            at: dest, withIntermediateDirectories: true)
        let res = try ArchiveEngine.extractMapped(
            from: archive, allowedRootPaths: [dest.path]
        ) { clean in
            dest.appendingPathComponent(clean).path
        }
        XCTAssertEqual(res.extractedFiles, 1)
        XCTAssertEqual(res.skippedSymlinks, 1)
    }

    /// CI run 118: a file entry whose intermediate
    /// directories do not exist yet (no directory entries
    /// in the archive) was rejected unsafeArchivePath —
    /// the ancestry check allowed only a missing final
    /// component. Legit staged restores must extract;
    /// a symlink ancestor escaping the root and a
    /// regular-file ancestor must still refuse.
    func testExtractCreatesMissingIntermediateDirectories()
        throws
    {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent(
                "OsmiumExtractNested-\(UUID().uuidString)",
                isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        try fm.createDirectory(
            at: root, withIntermediateDirectories: true)
        let payload = Data("data".utf8)
        func archive(_ name: String, _ entry: String) throws -> URL {
            let url = root.appendingPathComponent(name)
            try ArchiveEngine.createZip(entries: [
                ArchiveEntry(
                    rawName: entry, kind: .regularFile,
                    size: UInt64(payload.count),
                    permissions: 0o644, data: payload)
            ]).write(to: url)
            return url
        }
        let dest = root.appendingPathComponent(
            "out", isDirectory: true)
        try fm.createDirectory(
            at: dest, withIntermediateDirectories: true)
        let res = try ArchiveEngine.extractMapped(
            from: try archive(
                "nested.zip", "Documents/Sub/file.txt"),
            allowedRootPaths: [dest.path]
        ) { clean in
            dest.appendingPathComponent(clean).path
        }
        XCTAssertEqual(res.extractedFiles, 1)
        XCTAssertEqual(
            try Data(contentsOf: dest.appendingPathComponent(
                "Documents/Sub/file.txt")),
            payload)

        // Symlink ancestor escaping the allowed root.
        let outside = root.appendingPathComponent(
            "outside", isDirectory: true)
        try fm.createDirectory(
            at: outside, withIntermediateDirectories: true)
        try fm.createSymbolicLink(
            at: dest.appendingPathComponent("link"),
            withDestinationURL: outside)
        XCTAssertThrowsError(
            try ArchiveEngine.extractMapped(
                from: try archive("escape.zip", "link/evil.txt"),
                allowedRootPaths: [dest.path]
            ) { clean in
                dest.appendingPathComponent(clean).path
            })
        XCTAssertFalse(fm.fileExists(
            atPath: outside.appendingPathComponent(
                "evil.txt").path))

        // Regular-file ancestor: ENOTDIR, still unsafe.
        try payload.write(
            to: dest.appendingPathComponent("blocker"))
        XCTAssertThrowsError(
            try ArchiveEngine.extractMapped(
                from: try archive(
                    "blocked.zip", "blocker/file.txt"),
                allowedRootPaths: [dest.path]
            ) { clean in
                dest.appendingPathComponent(clean).path
            })
    }

    /// Gate stage 48: restoring into a container that
    /// holds Osmium's own backup/journal state is refused
    /// at plan, before the purge can destroy rollback.
    @MainActor
    func testRestoreIntoOwnStateContainerRefused()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "OwnStateTarget")
        defer { harness.cleanup() }
        let source = try harness.makeNativeBackupDirectory()
        let stat = try XCTUnwrap(
            try? PosixStat.lstat(
                path: harness.root.path).get())
        let target = AppInstance(
            bundleID: harness.bundleID,
            displayName: "Own",
            origin: .native,
            dataContainerPath: harness.root.path,
            dataIdentity: ContainerFileIdentity(
                device: stat.device, inode: stat.inode,
                mode: stat.mode,
                canonicalPath: AppPathSafety.canonicalPath(
                    harness.root.path)))
        let session = try await harness.service
            .makeAuthorizedSession()
        do {
            _ = try await harness.service.planRestore(
                session: session,
                request: AppRestorePlanRequest(
                    backupURL: source, target: target))
            XCTFail("own-state target must throw at plan")
        } catch {
            // Expected.
        }
        await harness.service.releaseSession(session)
    }

    /// Gate stage 48: a forged journal pointing rollback
    /// at a directory outside the discovery roots is set
    /// aside, never purged.
    @MainActor
    func testForgedJournalOutsideRootsSetAside()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedJournal")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let outside = harness.root.appendingPathComponent(
            "outside-container", isDirectory: true)
        try fm.createDirectory(
            at: outside, withIntermediateDirectories: true)
        try Data("keep".utf8).write(
            to: outside.appendingPathComponent("keep.txt"))
        let stat = try XCTUnwrap(
            try? PosixStat.lstat(path: outside.path).get())
        let store = FileAppRestoreJournalStore(
            storagePaths: harness.paths)
        _ = try await store.saveRestoreJournal(
            AppRestoreJournal(
                bundleID: harness.bundleID,
                instanceID: "forged-instance",
                assetID: "forged-asset",
                containerPath: outside.path,
                backupPath: outside.path,
                safetyBackupPath: harness.paths.rootDirectory
                    .appendingPathComponent(
                        "AppBackups/safety").path,
                containerDevice: stat.device,
                containerInode: stat.inode))
        let session = try await harness.service
            .makeAuthorizedSession()
        let recovery = try await harness.service
            .recoverInterruptedRestore(session: session)
        await harness.service.releaseSession(session)
        XCTAssertEqual(recovery.fate, .setAside)
        XCTAssertFalse(recovery.recovered)
        XCTAssertTrue(fm.fileExists(
            atPath: outside.appendingPathComponent(
                "keep.txt").path))
    }

    /// Gate stage 49: a forged instance record pointing
    /// outside the discovery roots never validates, even
    /// with a self-consistent identity pin — backup/
    /// restore must not read or purge there.
    @MainActor
    func testForgedInstanceOutsideRootsRefused()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedInstance")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let outside = harness.root.appendingPathComponent(
            "outside-instance", isDirectory: true)
        try fm.createDirectory(
            at: outside.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        let stat = try XCTUnwrap(
            try? PosixStat.lstat(path: outside.path).get())
        let forged = AppInstance(
            bundleID: harness.bundleID,
            displayName: "Forged",
            origin: .native,
            dataContainerPath: outside.path,
            dataIdentity: ContainerFileIdentity(
                device: stat.device, inode: stat.inode,
                mode: stat.mode,
                canonicalPath: AppPathSafety.canonicalPath(
                    outside.path)))
        let session = try await harness.service
            .makeAuthorizedSession()
        XCTAssertThrowsError(
            try session.resolver.validateInstance(forged))
        await harness.service.releaseSession(session)
    }

    /// Gate stage 49: a forged journal naming a victim
    /// container under a discovery root (shape-valid,
    /// identifier mismatched) is set aside, never purged;
    /// same for an unanchored LC guest shape with a
    /// planted matching marker.
    @MainActor
    func testForgedJournalVictimContainerSetAside()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedJournalVictim")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let victim = harness.applicationDataRoot
            .appendingPathComponent(
                "UUID-VICTIM", isDirectory: true)
        try fm.createDirectory(
            at: victim.appendingPathComponent(
                "Documents", isDirectory: true),
            withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "com.example.victim", at: victim)
        try Data("keep".utf8).write(
            to: victim.appendingPathComponent(
                "Documents/keep.txt"))
        let stat = try XCTUnwrap(
            try? PosixStat.lstat(path: victim.path).get())
        let store = FileAppRestoreJournalStore(
            storagePaths: harness.paths)
        _ = try await store.saveRestoreJournal(
            AppRestoreJournal(
                bundleID: harness.bundleID,
                instanceID: "forged-instance",
                assetID: "forged-asset",
                containerPath: victim.path,
                backupPath: victim.path,
                safetyBackupPath: harness.paths.rootDirectory
                    .appendingPathComponent(
                        "AppBackups/safety").path,
                containerDevice: stat.device,
                containerInode: stat.inode))
        let session = try await harness.service
            .makeAuthorizedSession()
        let recovery = try await harness.service
            .recoverInterruptedRestore(session: session)
        await harness.service.releaseSession(session)
        XCTAssertEqual(recovery.fate, .setAside)
        XCTAssertFalse(recovery.recovered)
        XCTAssertTrue(fm.fileExists(
            atPath: victim.appendingPathComponent(
                "Documents/keep.txt").path))
    }

    /// Gate stage 50: a forged LC journal whose
    /// guest-local group target sits under a *different*
    /// guest (valid marker, wrong app/instance) is set
    /// aside, never rolled back over the victim guest.
    @MainActor
    func testForgedJournalVictimGuestGroupSetAside()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ForgedJournalGuestGroup",
            bundleID: "com.example.LiveContainer")
        defer { harness.cleanup() }
        let fm = FileManager.default
        func makeGuest(
            _ uuid: String, appID: String
        ) throws -> URL {
            let guest = harness.containerURL
                .appendingPathComponent(
                    "Documents/Data/Application/\(uuid)",
                    isDirectory: true)
            try fm.createDirectory(
                at: guest.appendingPathComponent(
                    "Documents", isDirectory: true),
                withIntermediateDirectories: true)
            let marker = try PropertyListSerialization
                .data(
                    fromPropertyList: [
                        "appIdentifier": appID],
                    format: .xml, options: 0)
            try marker.write(to: guest
                .appendingPathComponent(
                    "LCContainerInfo.plist"))
            return guest
        }
        let guest = try makeGuest(
            UUID().uuidString,
            appID: "com.example.guest")
        let victim = try makeGuest(
            UUID().uuidString,
            appID: "com.example.victim")
        let gid = "group.com.example.guest"
        let victimGroup = victim.appendingPathComponent(
            "LCAppGroup/\(gid)", isDirectory: true)
        try fm.createDirectory(
            at: victimGroup,
            withIntermediateDirectories: true)
        try Data("keep".utf8).write(
            to: victimGroup.appendingPathComponent(
                "keep.txt"))
        let stat = try XCTUnwrap(
            try? PosixStat.lstat(path: guest.path).get())
        let backupRoot = harness.paths.rootDirectory
            .appendingPathComponent(
                "AppBackups", isDirectory: true)
        let store = FileAppRestoreJournalStore(
            storagePaths: harness.paths)
        _ = try await store.saveRestoreJournal(
            AppRestoreJournal(
                bundleID: "com.example.guest",
                instanceID: "forged-instance",
                assetID: "forged-asset",
                containerPath: guest.path,
                backupPath: guest.path,
                safetyBackupPath: backupRoot
                    .appendingPathComponent("safety")
                    .path,
                containerDevice: stat.device,
                containerInode: stat.inode,
                isLiveContainer: true,
                groupSafetyPaths: [
                    gid: backupRoot
                        .appendingPathComponent(
                            "group-safety").path],
                groupTargetPaths: [
                    gid: victimGroup.path]))
        let session = try await harness.service
            .makeAuthorizedSession()
        let recovery = try await harness.service
            .recoverInterruptedRestore(session: session)
        await harness.service.releaseSession(session)
        XCTAssertEqual(recovery.fate, .setAside)
        XCTAssertFalse(recovery.recovered)
        XCTAssertTrue(fm.fileExists(
            atPath: victimGroup.appendingPathComponent(
                "keep.txt").path))
    }

    /// Gate stage 50: inspect folds "__macosx/" like
    /// extract (stage 49) and reads case-variant marker
    /// names, so the descriptor declares only real parts
    /// and the manifest's bundle, not junk-tree content
    /// or the filename fallback.
    @MainActor
    func testInspectMacosxTreeAndCaseMarker()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "InspectMacosx")
        defer { harness.cleanup() }
        let manifest = try PropertyListSerialization
            .data(
                fromPropertyList: [
                    "BundleID": harness.bundleID],
                format: .xml, options: 0)
        func entry(
            _ name: String, _ data: Data
        ) -> ArchiveEntry {
            ArchiveEntry(
                rawName: name, kind: .regularFile,
                size: UInt64(data.count),
                permissions: 0o644, data: data)
        }
        let archive = harness.root.appendingPathComponent(
            "com.example.other.zip")
        try ArchiveEngine.createZip(entries: [
            entry(
                "__macosx/Documents/junk.txt",
                Data("junk".utf8)),
            entry(
                "Library/real.txt",
                Data("real".utf8)),
            entry(".WQBACKUP.PLIST", manifest)
        ]).write(to: archive)
        let descriptor = try XCTUnwrap(
            try harness.service
                .inspectBackup(at: archive).first)
        XCTAssertEqual(
            descriptor.bundleID, harness.bundleID)
        XCTAssertEqual(descriptor.parts, ["Library"])
    }

    /// Gate stage 50: an unpacked ADBK folder's
    /// case-variant ".PLIST" group pref is declared and
    /// staged under the canonical pref name, not omitted
    /// from a verified restore.
    @MainActor
    func testUnpackedADBKCaseVariantGroupPref()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ADBKCasePref")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        try fm.createDirectory(
            at: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents",
                isDirectory: true),
            withIntermediateDirectories: true)
        try fm.createDirectory(
            at: dir.appendingPathComponent(
                "___groups___", isDirectory: true),
            withIntermediateDirectories: true)
        let binfo = try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
        try binfo.write(
            to: dir.appendingPathComponent("Binfo.plist"))
        try Data("doc".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/x.txt"))
        let gid = "group.com.example.fixture"
        try Data("pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/\(gid).PLIST"))
        let descriptor = try XCTUnwrap(
            try harness.service
                .inspectBackup(at: dir).first)
        XCTAssertEqual(descriptor.groups, [gid])
        let receipt = try harness.service.stageImport(
            descriptor: descriptor, targetInstance: nil)
        defer {
            harness.service.discardStagedImport(receipt)
        }
        let groupRoot = try XCTUnwrap(
            receipt.staged.groupStagingRoots[gid])
        XCTAssertTrue(fm.fileExists(
            atPath: groupRoot.appendingPathComponent(
                "Library/Preferences/\(gid).plist")
                .path))
    }

    /// Gate stage 46: a planned part with no staged copy
    /// fails before the safety backup/journal, not after
    /// live parts were restored and rolled back.
    @MainActor
    func testExecuteMissingStagedPartFailsBeforeSafety()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "MissingStagedPart")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let dir = harness.root.appendingPathComponent(
            "it2", isDirectory: true)
        try fm.createDirectory(
            at: dir, withIntermediateDirectories: true)
        let info: [String: Any] = [
            "id": harness.bundleID,
            "groups": ["../../evil"]
        ]
        try PropertyListSerialization.data(
            fromPropertyList: info, format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Info.plist"))
        let payload = Data("restored".utf8)
        try ArchiveEngine.createTarGzip(entries: [
            ArchiveEntry(
                rawName: "Documents/restored.txt",
                kind: .regularFile,
                size: UInt64(payload.count),
                permissions: 0o644, data: payload)
        ]).write(to: dir.appendingPathComponent(
            "Data.tar.gz"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await session.restorePlanner
            .planRestore(backupURL: dir, target: instance)
        // The invalid declared group is named dropped, so
        // the restore could only ever read partial.
        XCTAssertEqual(plan.droppedGroups, ["../../evil"])
        XCTAssertEqual(
            plan.partsToRestore, ["Documents", "Library"])
        do {
            _ = try await session.restorePlanner
                .executeRestore(plan: plan)
            XCTFail("missing staged Library must throw")
        } catch {}
        await harness.service.releaseSession(session)
        XCTAssertFalse(fm.fileExists(
            atPath: harness.containerURL.appendingPathComponent(
                "Documents/restored.txt").path))
        let history = try harness.service.backupHistory(
            instance: instance)
        XCTAssertTrue(
            history.records.isEmpty,
            "no safety backup for a plan that never started")
        let journal = try await harness.service
            .hasActiveRestoreJournal()
        XCTAssertFalse(journal)
    }

    /// Gate stage 46: cancellation landing after the
    /// first part still stops the group loop and rolls
    /// back, instead of restoring groups and committing.
    @MainActor
    func testCancelAfterFirstPartStopsGroupRestore()
        async throws
    {
        struct CancelHook: AppRestoreFaultHook {
            let token: AppCancellationToken
            func shouldInterrupt(
                at stage: AppRestoreFaultStage
            ) async throws {
                if stage == .afterFirstPartRestoredBeforeCommit {
                    token.cancel()
                }
            }
        }
        let harness = try AppToolboxHarness(
            name: "CancelGroupRestore")
        defer { harness.cleanup() }
        let fm = FileManager.default
        // Group container the resolver matches to the app.
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP",
            isDirectory: true)
        try fm.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.fixture",
            at: groupURL)
        // Unpacked ADBK with one part (so the cancel
        // lands between the part loop and the group loop)
        // and a group pref.
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/group.com.example.fixture.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        XCTAssertEqual(
            instance.appGroupPaths.keys.sorted(),
            ["group.com.example.fixture"])
        let plan = try await session.restorePlanner
            .planRestore(backupURL: dir, target: instance)
        XCTAssertEqual(
            plan.groupsToRestore,
            ["group.com.example.fixture"])
        let token = AppCancellationToken()
        do {
            _ = try await session.restorePlanner
                .executeRestore(
                    plan: plan,
                    faultHook: CancelHook(token: token),
                    cancellation: token)
            XCTFail("cancelled restore must throw")
        } catch {}
        await harness.service.releaseSession(session)
        XCTAssertFalse(fm.fileExists(
            atPath: groupURL.appendingPathComponent(
                "Library/Preferences/group.com.example.fixture.plist")
                .path),
            "group must not restore after cancellation")
        XCTAssertFalse(fm.fileExists(
            atPath: harness.containerURL.appendingPathComponent(
                "Documents/restored.txt").path),
            "rollback must undo the first part")
    }

    /// Grok Low8 (FD): omitting activeCustomTargets defaults to
    /// "none configured", so a custom entry is refused instead
    /// of deleting unchecked.
    @MainActor
    func testCleanFDDefaultActiveCustomTargetsRejectsCustom()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let customDir = container.appendingPathComponent("Library/Media")
        try FileManager.default.createDirectory(
            at: customDir, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 128).write(
            to: customDir.appendingPathComponent("clip.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let scanner = CacheScanner()
        let scanned = await scanner.scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        let entry = try XCTUnwrap(scanned.entries.first)

        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy())
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, [entry.id])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: customDir.appendingPathComponent("clip.bin").path),
            "default must check, not skip the check")
        await lease.close()
    }

    /// Grok Low8 (plain path): same default in CacheScanner.clean.
    @MainActor
    func testPlainCleanDefaultActiveCustomTargetsRejectsCustom()
        async throws
    {
        let harness = try AppToolboxHarness(name: "PlainCustomDefault")
        defer { harness.cleanup() }
        let media = harness.containerURL
            .appendingPathComponent("Library/Media", isDirectory: true)
        try FileManager.default.createDirectory(
            at: media, withIntermediateDirectories: true)
        try Data(repeating: 9, count: 128).write(
            to: media.appendingPathComponent("clip.bin"))
        let custom = CacheCustomTarget(
            bundleID: harness.bundleID, appName: "Fixture",
            containerPath: harness.containerURL.path,
            relativePath: "Library/Media", isFile: false,
            autoSelect: true)
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(customTargets: [custom]))
        let entry = try XCTUnwrap(scanned.report.entries.first {
            $0.kind == .customDirectory
        })

        XCTAssertFalse(entry.limited)
        let result = CacheScanner().clean(entries: [entry])
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, [entry.id])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: media.appendingPathComponent("clip.bin").path),
            "default must check, not skip the check")
    }

    /// Grok Med4: a cancelled rescan (empty entries) merged over
    /// the previous report keeps the previous list, marked
    /// cancelled/incomplete — never an empty list while files
    /// remain.
    @MainActor
    func testMergedReportCancelledRescanKeepsPreviousEntries() {
        func makeEntry(_ id: String) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: .appCacheAndTemp, instanceID: id,
                bundleID: "com.example.\(id)", displayName: id,
                containerPath: "/tmp/\(id)", containerIdentity: nil,
                targetSnapshots: [],
                cacheLogicalBytes: 100, cacheAllocatedBytes: 100,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true)
        }
        let previous = CacheScanReport(
            entries: [makeEntry("a"), makeEntry("b")],
            checkedContainers: 2, limitedContainers: 0,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 200,
            totalReclaimableAllocatedBytes: 200,
            completed: true, cancelled: false,
            notes: [], scannedAt: Date())
        let rescan = CacheScanReport(
            entries: [], checkedContainers: 0, limitedContainers: 0,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: true,
            notes: ["rescan skipped"], scannedAt: Date())

        let merged = CleanerViewModel.mergedReport(
            previous: previous, cleanedEntryIDs: ["a"],
            rescan: rescan)
        XCTAssertEqual(merged.entries.map(\.id), ["a", "b"])
        XCTAssertTrue(merged.cancelled)
        XCTAssertFalse(merged.completed)
        XCTAssertEqual(merged.notes, ["rescan skipped"])
        XCTAssertEqual(merged.scannedAt, previous.scannedAt)
    }

    /// Stage 24: limited containers no entry row names
    /// (identity unreadable) survive the post-clean merge in
    /// the limited count instead of vanishing from the display
    /// while their note remains.
    @MainActor
    func testMergedReportKeepsHiddenLimitedCount() {
        let previous = CacheScanReport(
            entries: [], checkedContainers: 2, limitedContainers: 1,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false,
            notes: ["identity unreadable"], scannedAt: Date())
        let rescan = CacheScanReport(
            entries: [], checkedContainers: 1, limitedContainers: 1,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false,
            notes: ["identity unreadable"], scannedAt: Date())
        let merged = CleanerViewModel.mergedReport(
            previous: previous, cleanedEntryIDs: [],
            rescan: rescan)
        XCTAssertEqual(merged.limitedContainers, 1)
        XCTAssertFalse(merged.completed)
        // Stage 35: a scoped rescan suppresses the guest
        // remainder (limited 0, completed) — the merged count
        // must still carry the previous full scan's unnamed
        // remainder its note names.
        let scopedRescan = CacheScanReport(
            entries: [], checkedContainers: 1, limitedContainers: 0,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: true, cancelled: false,
            notes: [], scannedAt: Date())
        let mergedScoped = CleanerViewModel.mergedReport(
            previous: previous, cleanedEntryIDs: [],
            rescan: scopedRescan)
        XCTAssertEqual(mergedScoped.limitedContainers, 1)
        XCTAssertFalse(mergedScoped.completed)
    }

    /// Gate stage 4 (L2): a scoped-missing rescan counts
    /// every unidentified container in its unnamed
    /// remainder, including one the previous full scan
    /// already shows as an unknown row the merge keeps —
    /// merged limitedContainers must show that container
    /// once, not twice. A genuinely unnamed remainder on
    /// top (previous or rescan side) still adds, and the
    /// merged report never reads completed.
    @MainActor
    func testMergedReportScopedMissingUnknownRowCountsOnce() {
        let unknown = CacheScanEntry(
            id: "cache:unknown:/tmp/AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            kind: .appCacheAndTemp,
            instanceID: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            bundleID: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            displayName: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa",
            containerPath:
                "/tmp/AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
            containerIdentity: nil, targetSnapshots: [],
            cacheLogicalBytes: 0, cacheAllocatedBytes: 0,
            tempLogicalBytes: 0, tempAllocatedBytes: 0,
            cacheKnown: true, tempKnown: true,
            limited: true, excluded: false,
            selectedByDefault: false, identityVerified: false)
        func report(
            entries: [CacheScanEntry], limited: Int
        ) -> CacheScanReport {
            CacheScanReport(
                entries: entries, checkedContainers: 1,
                limitedContainers: limited, excludedCount: 0,
                totalReclaimableLogicalBytes: 0,
                totalReclaimableAllocatedBytes: 0,
                completed: false, cancelled: false,
                notes: [], scannedAt: Date())
        }
        let previous = report(entries: [unknown], limited: 1)
        // Scoped rescan missed its target; its remainder is
        // the same unknown container, no row of its own.
        let scopedMissing = report(entries: [], limited: 1)
        let merged = CleanerViewModel.mergedReport(
            previous: previous, cleanedEntryIDs: [],
            rescan: scopedMissing)
        XCTAssertEqual(merged.entries.count, 1)
        XCTAssertEqual(
            merged.limitedContainers, 1,
            "kept unknown row + scoped remainder is one container")
        XCTAssertFalse(merged.completed)
        // Rescan remainder naming the unknown container
        // plus one genuinely unnamed container still adds.
        let mergedExtra = CleanerViewModel.mergedReport(
            previous: previous, cleanedEntryIDs: [],
            rescan: report(entries: [], limited: 2))
        XCTAssertEqual(mergedExtra.limitedContainers, 2)
        XCTAssertFalse(mergedExtra.completed)
        // Previous unnamed remainder (stage 35) is not eaten
        // by the kept-row back-out.
        let previousWithRemainder = report(
            entries: [unknown], limited: 2)
        let mergedPrevious = CleanerViewModel.mergedReport(
            previous: previousWithRemainder,
            cleanedEntryIDs: [], rescan: scopedMissing)
        XCTAssertEqual(mergedPrevious.limitedContainers, 2)
        XCTAssertFalse(mergedPrevious.completed)
    }

    /// Gate stage 44: a rescan entry ID differing only
    /// in case replaces its previous row in the merge
    /// instead of duplicating it (and its bytes).
    @MainActor
    func testMergedReportFoldsEntryIDCase() {
        func makeEntry(_ id: String) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: .appCacheAndTemp,
                instanceID: id,
                bundleID: "com.example.fixture",
                displayName: id,
                containerPath: "/tmp/x",
                containerIdentity: nil,
                targetSnapshots: [],
                cacheLogicalBytes: 100,
                cacheAllocatedBytes: 100,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true)
        }
        let previous = CacheScanReport(
            entries: [makeEntry("cache:Com.Example:/UUID-1")],
            checkedContainers: 1, limitedContainers: 0,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 100,
            totalReclaimableAllocatedBytes: 100,
            completed: true, cancelled: false,
            notes: [], scannedAt: Date())
        let rescan = CacheScanReport(
            entries: [makeEntry("cache:com.example:/uuid-1")],
            checkedContainers: 1, limitedContainers: 0,
            excludedCount: 0,
            totalReclaimableLogicalBytes: 100,
            totalReclaimableAllocatedBytes: 100,
            completed: true, cancelled: false,
            notes: [], scannedAt: Date())
        let merged = CleanerViewModel.mergedReport(
            previous: previous,
            cleanedEntryIDs: ["cache:Com.Example:/UUID-1"],
            rescan: rescan)
        XCTAssertEqual(merged.entries.count, 1)
        XCTAssertEqual(
            merged.totalReclaimableAllocatedBytes, 100)
        XCTAssertEqual(
            CleanerViewModel.foldedSelection(
                ["cache:Com.Example:/UUID-1"],
                among: rescan.entries),
            ["cache:com.example:/uuid-1"])
    }

    /// Gate stage 4: purge deletes a metadata-named cache file
    /// (the purge root is the target, not a container root),
    /// unlinks a symlink without touching its target, and still
    /// deletes an unreadable regular file via the name-unlink
    /// fallback (directory write permission authorizes it).
    func testPurgeMetadataNameSymlinkAndUnreadableFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-purge-\(UUID().uuidString)")
        let purgeDir = root.appendingPathComponent(
            "purge", isDirectory: true)
        try FileManager.default.createDirectory(
            at: purgeDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: purgeDir.path)
            try? FileManager.default.removeItem(at: root)
        }
        let metadataNamed = purgeDir.appendingPathComponent(
            AppPathSafety.containerMetadataFileName)
        try Data(repeating: 1, count: 64).write(to: metadataNamed)
        let outside = root.appendingPathComponent("outside.bin")
        try Data(repeating: 2, count: 64).write(to: outside)
        let link = purgeDir.appendingPathComponent("link.bin")
        try FileManager.default.createSymbolicLink(
            at: link, withDestinationURL: outside)
        let unreadable = purgeDir.appendingPathComponent("locked.bin")
        try Data(repeating: 3, count: 64).write(to: unreadable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: unreadable.path)

        let outcome = try SafeTreeOperations.purgeDirectoryContents(
            at: purgeDir.path, protectedTopLevel: [])
        XCTAssertEqual(outcome.deletedItems, 3)
        XCTAssertTrue(outcome.failedPaths.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: metadataNamed.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: outside.path),
            "symlink target is never followed")
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: unreadable.path))
    }

    /// Gate stage 4: the plain-path clean records no remaining
    /// size when the re-measure cannot read the target — a fake
    /// zero would claim the residual was verified gone.
    @MainActor
    func testPlainCleanRemainingAbsentWhenRemeasureInaccessible()
        async throws
    {
        let harness = try AppToolboxHarness(name: "PlainRemaining")
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: harness.containerURL
                    .appendingPathComponent("Library/Caches").path)
            harness.cleanup()
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        let entry = try XCTUnwrap(scanned.report.entries.first {
            $0.kind == .appCacheAndTemp
        })
        XCTAssertFalse(entry.limited)
        // Caches becomes unreadable after the scan: purge fails
        // and the re-measure cannot verify what remains.
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000],
            ofItemAtPath: harness.containerURL
                .appendingPathComponent("Library/Caches").path)

        let cleaned = try await harness.service.cleanCaches(
            session: session,
            request: AppCacheCleanRequest(
                entries: [entry],
                scannedAt: scanned.report.scannedAt),
            rescan: AppCacheScanRequest())
        XCTAssertTrue(cleaned.result.cleanedEntryIDs.isEmpty)
        XCTAssertNil(
            cleaned.result.remainingAllocatedBytesByEntry[entry.id],
            "inaccessible re-measure must not report fake zero")
    }

    /// Gate stage 5: a target missing at scan time that appears
    /// before the clean is not what the user reviewed — the FD
    /// clean must keep it, fail the entry (never report it
    /// cleaned), and count it in the remaining size.
    @MainActor
    func testCleanFDTargetAppearedAfterScanIsNotCleaned()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let tmp = container.appendingPathComponent("tmp")
        try FileManager.default.removeItem(at: tmp)
        try Data(repeating: 1, count: 64).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        XCTAssertFalse(entry.limited)
        // tmp appears after the scan, with content.
        try FileManager.default.createDirectory(
            at: tmp, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 4096).write(
            to: tmp.appendingPathComponent("new.bin"))

        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty,
                      "appeared target means not cleaned")
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tmp.appendingPathComponent("new.bin").path),
            "appeared target is kept untouched")
        XCTAssertGreaterThan(
            result.remainingAllocatedBytesByEntry[entry.id] ?? 0,
            0, "remaining must include the appeared target")
        await lease.close()
    }

    /// Gate stage 5: a custom file swapped for a fifo after the
    /// scan must fail the clean, not block the open forever
    /// (O_NONBLOCK on both custom-file delete paths).
    @MainActor
    func testCleanFDCustomFileSwappedForFifoFailsNotHangs()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let media = container.appendingPathComponent("Library/Media")
        try FileManager.default.createDirectory(
            at: media, withIntermediateDirectories: true)
        let clip = media.appendingPathComponent("clip.bin")
        try Data(repeating: 9, count: 128).write(to: clip)
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media/clip.bin", isFile: true,
            autoSelect: true)
        let scanner = CacheScanner()
        let scanned = await scanner.scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        let entry = try XCTUnwrap(scanned.entries.first)
        XCTAssertFalse(entry.limited)
        try FileManager.default.removeItem(at: clip)
        XCTAssertEqual(
            clip.path.withCString { Darwin.mkfifo($0, 0o644) }, 0)

        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            activeCustomTargets: [custom])
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: clip.path), "fifo swap-in is never unlinked")
        await lease.close()
    }

    /// Gate stage 6: a target that exists as a regular file
    /// where a directory is expected (tmp replaced by a file)
    /// is present-but-unmeasurable, not known-empty: the scan
    /// must mark it limited instead of reporting a fake zero
    /// cleanable entry while the file sits there.
    @MainActor
    func testScanFDTargetAsRegularFileIsLimitedNotKnownEmpty()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let tmp = container.appendingPathComponent("tmp")
        try FileManager.default.removeItem(at: tmp)
        try Data(repeating: 2, count: 4096).write(to: tmp)
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease, roots: roots)
        let report = await CacheScanner().scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        XCTAssertTrue(entry.limited,
                      "tmp-as-file is not a known-empty target")
        XCTAssertFalse(entry.tempKnown)
        XCTAssertFalse(entry.selectedByDefault)
        let tmpSnapshot = try XCTUnwrap(entry.targetSnapshots.first {
            $0.relativePath == "tmp"
        })
        XCTAssertTrue(tmpSnapshot.existed)
        XCTAssertFalse(report.completed)
        await lease.close()
    }

    /// Gate stage 6: APFS is case-insensitive, so a case-variant
    /// spelling must not bypass the forbidden custom-target
    /// folders or the built-in overlap check.
    func testCustomTargetValidationIsCaseInsensitive() {
        XCTAssertFalse(AppPathSafety.isValidCustomCacheRelativePath(
            "Library/preferences/evil"))
        XCTAssertFalse(AppPathSafety.isValidCustomCacheRelativePath(
            "Library/COOKIES/evil"))
        XCTAssertTrue(AppPathSafety.isValidCustomCacheRelativePath(
            "Library/Media/clip.bin"))
        XCTAssertNotNil(AppPathSafety.customCacheOverlap(
            relative: "Library/caches/sub", others: []))
        XCTAssertNotNil(AppPathSafety.customCacheOverlap(
            relative: "TMP/sub", others: []))
    }

    /// Gate stage 7: case-fold-equal custom rows are the same
    /// target, not coverage of each other. With the exact !=
    /// guard, relativePath's case-insensitivity made both rows
    /// "covered" and both vanished from totals and plain clean
    /// with no cleaned/skipped/failed record. A strictly
    /// containing case-variant row still covers.
    func testWithoutCoveredCaseVariantDuplicatesDoNotCoverEachOther() {
        func custom(_ id: String, _ relative: String) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: .customDirectory,
                instanceID: "i1", bundleID: "com.example.app",
                displayName: "App",
                containerPath: "/containers/UUID-1",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: false,
                customRelativePath: relative)
        }
        let duplicates = CacheScanner.withoutCovered([
            custom("a", "Library/Media"),
            custom("b", "Library/media")
        ])
        XCTAssertEqual(duplicates.map(\.id), ["a", "b"])
        let nested = CacheScanner.withoutCovered([
            custom("outer", "Library/media"),
            custom("inner", "Library/Media/sub")
        ])
        XCTAssertEqual(nested.map(\.id), ["outer"])
    }

    /// Gate stage 16: coverage is for custom rows only. A
    /// forged crash/app entry carrying a customRelativePath
    /// inside a built-in target vanished in withoutCovered
    /// with no cleaned/skipped/failed record instead of
    /// reaching kind validation, which rejects it.
    func testWithoutCoveredKeepsForgedNonCustomEntries() {
        func entry(
            _ id: String, _ kind: CacheTargetKind,
            customRelativePath: String? = "Library/Caches/sub"
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: kind,
                instanceID: "i1", bundleID: "com.example.app",
                displayName: "App",
                containerPath: "/containers/UUID-1",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: false,
                customRelativePath: customRelativePath)
        }
        // "app" is the real built-in row (no custom metadata)
        // whose Library/Caches would have covered the forged
        // rows before the fix.
        let kept = CacheScanner.withoutCovered([
            entry("app", .appCacheAndTemp,
                  customRelativePath: nil),
            entry("crash", .crashLogs),
            entry("forged-app", .appCacheAndTemp)
        ])
        XCTAssertEqual(
            kept.map(\.id), ["app", "crash", "forged-app"])
    }

    /// Gate stage 17: a covering row that cannot itself clean
    /// (limited, excluded, custom-kind with no custom metadata,
    /// or no longer configured) must not make the covered row
    /// vanish from plain clean with no record. A configured,
    /// cleanable outer row still covers.
    func testWithoutCoveredKeepsRowsWhoseCoverCannotClean() {
        func entry(
            _ id: String, _ kind: CacheTargetKind,
            relative: String?,
            limited: Bool = false, excluded: Bool = false
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: kind,
                instanceID: "i1", bundleID: "com.example.app",
                displayName: "App",
                containerPath: "/containers/UUID-1",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: limited, excluded: excluded,
                selectedByDefault: false,
                customRelativePath: relative)
        }
        let inner = entry(
            "inner", .customDirectory, relative: "Library/Media/sub")
        for cover in [
            entry("outer", .customDirectory,
                  relative: "Library/Media", limited: true),
            entry("outer", .customDirectory,
                  relative: "Library/Media", excluded: true),
            entry("outer", .customDirectory, relative: nil),
            entry("outer", .appCacheAndTemp, relative: nil,
                  limited: true)
        ] {
            let insideBuiltIn = cover.kind == .appCacheAndTemp
            let kept = CacheScanner.withoutCovered([
                cover,
                insideBuiltIn
                    ? entry("inner", .customDirectory,
                            relative: "Library/Caches/sub")
                    : inner
            ])
            XCTAssertEqual(kept.map(\.id), ["outer", "inner"])
        }
        let outer = entry(
            "outer", .customDirectory, relative: "Library/Media")
        XCTAssertEqual(
            CacheScanner.withoutCovered(
                [outer, inner], activeCustomTargets: []
            ).map(\.id),
            ["outer", "inner"],
            "unconfigured outer must not cover")
        XCTAssertEqual(
            CacheScanner.withoutCovered(
                [outer, inner],
                activeCustomTargets: [CacheCustomTarget(
                    bundleID: "com.example.app", appName: "App",
                    containerPath: "/containers/UUID-1",
                    relativePath: "Library/Media")]
            ).map(\.id),
            ["outer"],
            "configured outer still covers")
    }

    /// Gate stage 18: a custom *file* row cannot cover a row
    /// beneath its path (deleting the file deletes no subtree),
    /// and a cover plain clean deems ineligible (policy-
    /// excluded, own-bundle, or stale/forged identity) must not
    /// make the covered row vanish with no record.
    func testWithoutCoveredFileAndIneligibleCoversDoNotCover() {
        func entry(
            _ id: String, _ kind: CacheTargetKind,
            relative: String?
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: kind,
                instanceID: "i1", bundleID: "com.example.app",
                displayName: "App",
                containerPath: "/containers/UUID-1",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: false,
                customRelativePath: relative)
        }
        let inner = entry(
            "inner", .customDirectory, relative: "Library/Media/sub")
        let fileCover = entry(
            "outer", .customFile, relative: "Library/Media")
        XCTAssertEqual(
            CacheScanner.withoutCovered([fileCover, inner])
                .map(\.id),
            ["outer", "inner"],
            "a custom file deletes no subtree")
        let dirCover = entry(
            "outer", .customDirectory, relative: "Library/Media")
        XCTAssertEqual(
            CacheScanner.withoutCovered(
                [dirCover, inner], eligibleCoverIndices: [])
                .map(\.id),
            ["outer", "inner"],
            "ineligible cover must not cover")
        XCTAssertEqual(
            CacheScanner.withoutCovered(
                [dirCover, inner], eligibleCoverIndices: [0])
                .map(\.id),
            ["outer"],
            "eligible cover still covers")
    }

    /// Gate stage 26: an invalid custom relative that is
    /// lexically inside a built-in ("Library/Caches/../../
    /// Documents") must not be covered away with no record —
    /// the cover purges only Caches, so the forged row has to
    /// reach validation and be rejected there. A valid custom
    /// row inside the built-in still dedups.
    func testWithoutCoveredKeepsInvalidCustomRelative() {
        func entry(
            _ id: String, _ kind: CacheTargetKind,
            relative: String?
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: kind,
                instanceID: "i1", bundleID: "com.example.app",
                displayName: "App",
                containerPath: "/containers/UUID-1",
                containerIdentity: nil, targetSnapshots: [],
                cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: false,
                customRelativePath: relative)
        }
        let app = entry("app", .appCacheAndTemp, relative: nil)
        let forged = entry(
            "forged", .customDirectory,
            relative: "Library/Caches/../../Documents")
        XCTAssertEqual(
            CacheScanner.withoutCovered([app, forged])
                .map(\.id),
            ["app", "forged"])
        let valid = entry(
            "valid", .customDirectory,
            relative: "Library/Caches/sub")
        XCTAssertEqual(
            CacheScanner.withoutCovered([app, valid])
                .map(\.id),
            ["app"])
    }

    /// Gate stage 26: a clean whose rescan ran but did not
    /// complete (limited containers left unchecked) is not
    /// fully cleaned, however clean the delete result looks.
    func testFullyCleanedRequiresCompletedRescan() {
        let result = CacheCleanResult(
            deletedLogicalBytes: 10, deletedAllocatedBytes: 10,
            deletedItemCount: 1, cleanedEntryIDs: ["a"],
            skippedExcludedIDs: [], skippedInvalidIDs: [],
            failures: [], cancelled: false)
        func report(completed: Bool) -> CacheScanReport {
            CacheScanReport(
                entries: [], checkedContainers: 1,
                limitedContainers: completed ? 0 : 1,
                excludedCount: 0,
                totalReclaimableLogicalBytes: 0,
                totalReclaimableAllocatedBytes: 0,
                completed: completed, cancelled: false)
        }
        XCTAssertFalse(
            AppCacheCleanOutcome(
                result: result, rescan: report(completed: false)
            ).isFullyCleaned)
        XCTAssertTrue(
            AppCacheCleanOutcome(
                result: result, rescan: report(completed: true)
            ).isFullyCleaned)
    }

    /// Gate stage 18: descriptor-relative nesting can exceed
    /// any path-named depth; purge must fail the entry
    /// honestly past its recursion cap, never crash.
    func testPurgeDeepTreeFailsHonestlyPastDepthCap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-deep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.removeItem(at: root)
        }
        var fd = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(fd, 0)
        for _ in 0..<600 {
            XCTAssertEqual(
                "d".withCString { Darwin.mkdirat(fd, $0, 0o755) }, 0)
            let next = "d".withCString {
                Darwin.openat(
                    fd, $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            XCTAssertGreaterThanOrEqual(next, 0)
            Darwin.close(fd)
            fd = next
        }
        let leaf = "leaf.bin".withCString {
            Darwin.openat(
                fd, $0, O_WRONLY | O_CREAT | O_CLOEXEC, 0o644)
        }
        XCTAssertGreaterThanOrEqual(leaf, 0)
        var byte: UInt8 = 1
        _ = Darwin.write(leaf, &byte, 1)
        Darwin.close(leaf)
        Darwin.close(fd)

        let outcome = try SafeTreeOperations.purgeDirectoryContents(
            at: root.path, protectedTopLevel: [])
        XCTAssertFalse(
            outcome.failedPaths.isEmpty,
            "past-cap subtree is a recorded failure, not a crash")
    }

    /// Gate stage 19: a cover that fails at its own turn must
    /// not make the covered row vanish. Outer purge deletes the
    /// inner row's directory but fails on an unreadable sibling,
    /// so outer is not cleaned; inner must still earn a record
    /// (here skipped-invalid: its target is already gone).
    @MainActor
    func testPlainCleanCoveredRowGetsRecordWhenCoverFails()
        async throws
    {
        let harness = try AppToolboxHarness(name: "CoveredRetry")
        let media = harness.containerURL
            .appendingPathComponent("Library/Media", isDirectory: true)
        let locked = media.appendingPathComponent(
            "locked", isDirectory: true)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: locked.path)
            harness.cleanup()
        }
        try FileManager.default.createDirectory(
            at: media.appendingPathComponent("sub", isDirectory: true),
            withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(
            to: media.appendingPathComponent("sub/clip.bin"))
        try FileManager.default.createDirectory(
            at: locked, withIntermediateDirectories: true)
        try Data(repeating: 2, count: 64).write(
            to: locked.appendingPathComponent("keep.bin"))
        let outer = CacheCustomTarget(
            bundleID: harness.bundleID, appName: "Fixture",
            containerPath: harness.containerURL.path,
            relativePath: "Library/Media", isFile: false)
        let inner = CacheCustomTarget(
            bundleID: harness.bundleID, appName: "Fixture",
            containerPath: harness.containerURL.path,
            relativePath: "Library/Media/sub", isFile: false)
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                customTargets: [outer, inner]))
        let entries = scanned.report.entries.filter {
            $0.kind == .customDirectory
        }
        XCTAssertEqual(entries.count, 2)
        let innerEntry = try XCTUnwrap(entries.first {
            $0.customRelativePath == "Library/Media/sub"
        })
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: locked.path)
        let result = CacheScanner().clean(
            entries: entries, activeCustomTargets: [outer, inner])
        XCTAssertFalse(
            result.cleanedEntryIDs.contains(innerEntry.id))
        XCTAssertTrue(
            result.skippedInvalidIDs.contains(innerEntry.id),
            "covered row must earn a record when its cover fails")
        XCTAssertTrue(result.failures.contains {
            $0.entryID == innerEntry.id
        })
    }

    /// A covered row whose cover cleaned was cleaned by
    /// that purge: it counts in cleanedEntryIDs (so the
    /// cleaned count and selection pruning see it), down a
    /// whole outer>mid>inner chain, and progress reaches
    /// the selected total.
    @MainActor
    func testPlainCleanCoveredRowsCountCleanedWhenCoverCleans()
        async throws
    {
        let harness = try AppToolboxHarness(name: "CoveredCleaned")
        defer { harness.cleanup() }
        let deep = harness.containerURL.appendingPathComponent(
            "Library/Media/sub/deep", isDirectory: true)
        try FileManager.default.createDirectory(
            at: deep, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64).write(
            to: deep.appendingPathComponent("clip.bin"))
        try Data(repeating: 2, count: 64).write(
            to: harness.containerURL.appendingPathComponent(
                "Library/Media/top.bin"))
        let targets = [
            "Library/Media", "Library/Media/sub",
            "Library/Media/sub/deep",
        ].map {
            CacheCustomTarget(
                bundleID: harness.bundleID, appName: "Fixture",
                containerPath: harness.containerURL.path,
                relativePath: $0, isFile: false)
        }
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(customTargets: targets))
        let entries = scanned.report.entries.filter {
            $0.kind == .customDirectory
        }
        XCTAssertEqual(entries.count, 3)
        final class Box: @unchecked Sendable {
            var events: [CacheOperationProgress] = []
        }
        let box = Box()
        let result = CacheScanner().clean(
            entries: entries, activeCustomTargets: targets,
            onProgress: { box.events.append($0) })
        XCTAssertEqual(
            Set(result.cleanedEntryIDs), Set(entries.map(\.id)),
            "covered rows count cleaned when their cover cleans")
        XCTAssertEqual(result.cleanedEntryIDs.count, entries.count)
        XCTAssertTrue(result.failures.isEmpty)
        XCTAssertTrue(result.skippedExcludedIDs.isEmpty)
        XCTAssertTrue(result.skippedInvalidIDs.isEmpty)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: deep.appendingPathComponent("clip.bin").path))
        let cleaning = box.events.filter {
            $0.stage == .cleaningEntries
        }
        XCTAssertEqual(cleaning.last?.completed, entries.count)
        XCTAssertEqual(cleaning.last?.total, entries.count)
    }

    /// Gate stage 19: a selected custom file that cannot be
    /// opened for reading (mode 000) still deletes by name,
    /// like purge's unreadable-file fallback, instead of
    /// failing every clean while directory write allows it.
    func testCleanFDUnreadableCustomFileDeletes() async throws {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let media = container.appendingPathComponent("Library/Media")
        try FileManager.default.createDirectory(
            at: media, withIntermediateDirectories: true)
        let clip = media.appendingPathComponent("clip.bin")
        try Data(repeating: 9, count: 128).write(to: clip)
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: instance.dataContainerPath,
            relativePath: "Library/Media/clip.bin", isFile: true,
            autoSelect: true)
        let scanner = CacheScanner()
        let scanned = await scanner.scanCustomTargetsFD(
            appDataLease: lease, instances: [instance],
            customTargets: [custom],
            exclusions: CacheExclusionPolicy())
        let entry = try XCTUnwrap(scanned.entries.first)
        XCTAssertFalse(entry.limited)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o000], ofItemAtPath: clip.path)
        let result = await scanner.cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy(),
            activeCustomTargets: [custom])
        XCTAssertEqual(result.cleanedEntryIDs, [entry.id])
        XCTAssertFalse(FileManager.default.fileExists(atPath: clip.path))
        await lease.close()
    }

    /// Gate stage 19: FD measure caps depth like purge instead
    /// of holding an unbounded ancestor fd stack into EMFILE.
    func testMeasureTreeFDDeepTreeIsInaccessiblePastCap() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-deep-measure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var fd = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(fd, 0)
        for _ in 0..<600 {
            XCTAssertEqual(
                "d".withCString { Darwin.mkdirat(fd, $0, 0o755) }, 0)
            let next = "d".withCString {
                Darwin.openat(
                    fd, $0,
                    O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            }
            XCTAssertGreaterThanOrEqual(next, 0)
            Darwin.close(fd)
            fd = next
        }
        Darwin.close(fd)
        let rootFD = root.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        }
        XCTAssertGreaterThanOrEqual(rootFD, 0)
        defer { Darwin.close(rootFD) }
        var seen = Set<FileIdentityKey>()
        let measure = HardLinkDeduplicatingWalker.measureTreeFD(
            rootFD: rootFD, displayPath: root.path,
            seenIdentities: &seen)
        XCTAssertGreaterThan(
            measure.inaccessibleCount, 0,
            "past-cap subtree is inaccessible, not a fake complete measure")
        XCTAssertFalse(measure.cancelled)
    }

    /// Gate stage 8: plain clean must whitelist by kind exactly
    /// like cleanFD. Keying validation off customRelativePath
    /// presence let a forged app-cache entry name Documents as
    /// one of its two snapshots (identity matching) and purge
    /// it; a custom-kind entry with no customRelativePath fell
    /// into the same unchecked branch.
    @MainActor
    func testPlainCleanWhitelistRejectsForgedDocumentsTarget()
        async throws
    {
        let harness = try AppToolboxHarness(name: "PlainWhitelist")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let scanned = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        let entry = try XCTUnwrap(scanned.report.entries.first {
            $0.kind == .appCacheAndTemp
        })
        let documents = harness.containerURL
            .appendingPathComponent("Documents")
        guard case .success(let docStat) =
                PosixStat.lstat(path: documents.path) else {
            return XCTFail("Documents stat failed")
        }
        let tmpSnapshot = try XCTUnwrap(entry.targetSnapshots.first {
            $0.relativePath == "tmp"
        })
        func forged(kind: CacheTargetKind) -> CacheScanEntry {
            CacheScanEntry(
                id: entry.id, kind: kind,
                instanceID: entry.instanceID,
                bundleID: entry.bundleID,
                displayName: entry.displayName,
                containerPath: entry.containerPath,
                containerIdentity: entry.containerIdentity,
                targetSnapshots: [
                    CacheTargetSnapshot(
                        path: documents.path,
                        relativePath: "Documents",
                        existed: true, identityKnown: true,
                        device: docStat.device,
                        inode: docStat.inode,
                        fileTypeMode: docStat.fileType),
                    tmpSnapshot
                ],
                cacheLogicalBytes: entry.cacheLogicalBytes,
                cacheAllocatedBytes: entry.cacheAllocatedBytes,
                tempLogicalBytes: entry.tempLogicalBytes,
                tempAllocatedBytes: entry.tempAllocatedBytes,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true)
        }
        for kind in [CacheTargetKind.appCacheAndTemp,
                     .customDirectory, .customFile] {
            let result = CacheScanner().clean(
                entries: [forged(kind: kind)],
                scannedAt: scanned.report.scannedAt)
            XCTAssertTrue(result.cleanedEntryIDs.isEmpty,
                          "\(kind) must not clean")
            XCTAssertEqual(result.skippedInvalidIDs, [entry.id])
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: documents
                    .appendingPathComponent("keep.txt").path),
                "Documents is never a cleanable target (\(kind))")
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: harness.containerURL
                    .appendingPathComponent("tmp/scratch.bin").path),
                "invalid entry purges nothing, tmp included")
        }
    }

    /// Gate stage 15: plain clean must mirror the FD crash
    /// whitelist. A crash-kind entry naming any directory
    /// (identity matching) purged it unchecked; now only
    /// crash directories the current grant carries clean,
    /// and the default (no grant paths) rejects.
    func testPlainCleanCrashEntryNeedsGrantPath() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-crash-plain-\(UUID().uuidString)")
        let crashDir = root.appendingPathComponent(
            "CrashReporter", isDirectory: true)
        try FileManager.default.createDirectory(
            at: crashDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let keep = crashDir.appendingPathComponent("keep.crash")
        try Data(repeating: 7, count: 128).write(to: keep)
        guard case .success(let dirStat) =
                PosixStat.lstat(path: crashDir.path) else {
            return XCTFail("crash dir stat failed")
        }
        func entry(
            customRelativePath: String? = nil
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: "crash-logs", kind: .crashLogs,
                instanceID: nil, bundleID: nil,
                displayName: "Crash Logs",
                containerPath: nil, containerIdentity: nil,
                targetSnapshots: [CacheTargetSnapshot(
                    path: crashDir.path, relativePath: nil,
                    existed: true, identityKnown: true,
                    device: dirStat.device, inode: dirStat.inode,
                    fileTypeMode: dirStat.fileType)],
                cacheLogicalBytes: 128,
                cacheAllocatedBytes: 4096,
                tempLogicalBytes: 0, tempAllocatedBytes: 0,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true,
                customRelativePath: customRelativePath)
        }
        // No grant paths: rejected, nothing purged.
        var result = CacheScanner().clean(entries: [entry()])
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, ["crash-logs"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: keep.path))
        // Smuggled custom metadata: rejected even when allowed.
        result = CacheScanner().clean(
            entries: [entry(customRelativePath: "Documents/keep")],
            allowedCrashLogPaths: [crashDir.path])
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, ["crash-logs"])
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: keep.path))
        // Grant carries the directory: cleans.
        result = CacheScanner().clean(
            entries: [entry()],
            allowedCrashLogPaths: [crashDir.path])
        XCTAssertEqual(result.cleanedEntryIDs, ["crash-logs"])
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: keep.path))
    }

    /// Gate stage 20: plain scan `completed` must account for
    /// every limited row it produced. Custom and crash limited
    /// rows were never counted, so a partial plain scan read
    /// completed and replayed from the 5-minute cache as truth;
    /// a crash path with unsafe symlink ancestry was dropped
    /// entirely, leaving no entry and a completed report. An
    /// excluded row is the opposite: a designed skip whose
    /// limitedness must not poison `completed` for the rest.
    func testPlainScanCompletedCountsCustomCrashLimitedNotExcluded()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-scan-completed-\(UUID().uuidString)")
        let container = root.appendingPathComponent(
            "UUID-1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Caches", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "tmp", isDirectory: true),
            withIntermediateDirectories: true)
        // Custom file target that is really a directory:
        // present but unmeasurable as a file, so limited.
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library/Media", isDirectory: true),
            withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let instance = AppInstance(
            bundleID: "com.example.scan", displayName: "Scan",
            origin: .native,
            dataContainerPath: container.path)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: container.path,
            relativePath: "Library/Media", isFile: true)
        let customReport = CacheScanner().scan(
            instances: [instance], customTargets: [custom])
        let customEntry = try XCTUnwrap(
            customReport.entries.first { $0.kind == .customFile })
        XCTAssertTrue(customEntry.limited)
        XCTAssertFalse(
            customReport.completed,
            "custom limited row must not read completed")
        XCTAssertGreaterThan(customReport.limitedContainers, 0)

        // Crash path that is a dangling symlink: unsafe ancestry,
        // limited entry present, never a completed empty scan.
        let crashLink = root.appendingPathComponent("CrashReporter")
        try FileManager.default.createSymbolicLink(
            at: crashLink,
            withDestinationURL: root.appendingPathComponent(
                "missing-target"))
        let crashReport = CacheScanner().scan(
            instances: [], crashLogPaths: [crashLink.path])
        let crashEntry = try XCTUnwrap(
            crashReport.entries.first { $0.kind == .crashLogs })
        XCTAssertTrue(crashEntry.limited)
        XCTAssertFalse(crashReport.completed)
        XCTAssertGreaterThan(crashReport.limitedContainers, 0)

        // Excluded + limited (container path is a regular file,
        // so identity/targets are unreadable): designed skip,
        // completed stands for the remaining (empty) scan.
        let fileContainer = root.appendingPathComponent("UUID-2")
        try Data(repeating: 1, count: 16).write(to: fileContainer)
        let excludedInstance = AppInstance(
            bundleID: "com.example.excluded",
            displayName: "Excluded", origin: .native,
            dataContainerPath: fileContainer.path)
        let excludedReport = CacheScanner().scan(
            instances: [excludedInstance],
            exclusions: CacheExclusionPolicy(
                excludedBundleIDs: ["com.example.excluded"]))
        let excludedEntry = try XCTUnwrap(
            excludedReport.entries.first)
        XCTAssertTrue(excludedEntry.excluded)
        XCTAssertTrue(excludedEntry.limited)
        XCTAssertTrue(
            excludedReport.completed,
            "excluded limited row must not poison completed")
        XCTAssertEqual(excludedReport.limitedContainers, 0)
    }

    /// Gate stage 21: plain scan must read a directory target
    /// that is really a regular file as limited, exactly like
    /// the FD measure. `measureTree` counts a file root as
    /// reclaimable bytes, so Caches-as-file was known,
    /// selected by default, and completed — while clean's
    /// purge could only fail ENOTDIR on it. Same for a custom
    /// directory target and a crash-log path that is a file.
    func testPlainScanDirectoryTargetAsFileIsLimited()
        throws
    {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent(
                "osmium-scan-file-target-\(UUID().uuidString)")
        let container = root.appendingPathComponent(
            "UUID-1", isDirectory: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "Library", isDirectory: true),
            withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: container.appendingPathComponent(
                "tmp", isDirectory: true),
            withIntermediateDirectories: true)
        // Library/Caches and the custom directory target are
        // regular files, not directories.
        try Data(repeating: 1, count: 4096).write(
            to: container.appendingPathComponent("Library/Caches"))
        try Data(repeating: 2, count: 4096).write(
            to: container.appendingPathComponent("Library/Media"))
        defer { try? FileManager.default.removeItem(at: root) }
        let instance = AppInstance(
            bundleID: "com.example.filetarget",
            displayName: "FileTarget", origin: .native,
            dataContainerPath: container.path)
        let custom = CacheCustomTarget(
            bundleID: instance.bundleID, instanceID: instance.id,
            appName: instance.displayName,
            containerPath: container.path,
            relativePath: "Library/Media", isFile: false)
        let report = CacheScanner().scan(
            instances: [instance], customTargets: [custom])
        let appEntry = try XCTUnwrap(
            report.entries.first { $0.kind == .appCacheAndTemp })
        XCTAssertTrue(
            appEntry.limited,
            "Caches-as-file is not a known cleanable target")
        XCTAssertFalse(appEntry.cacheKnown)
        XCTAssertFalse(appEntry.selectedByDefault)
        let customEntry = try XCTUnwrap(
            report.entries.first { $0.kind == .customDirectory })
        XCTAssertTrue(customEntry.limited)
        XCTAssertFalse(customEntry.selectedByDefault)
        XCTAssertFalse(report.completed)
        XCTAssertGreaterThan(report.limitedContainers, 0)
        XCTAssertEqual(report.totalReclaimableAllocatedBytes, 0)

        // Crash-log path that is a regular file: limited entry,
        // never a completed reclaimable one.
        let crashFile = root.appendingPathComponent("CrashReporter")
        try Data(repeating: 3, count: 4096).write(to: crashFile)
        let crashReport = CacheScanner().scan(
            instances: [], crashLogPaths: [crashFile.path])
        let crashEntry = try XCTUnwrap(
            crashReport.entries.first { $0.kind == .crashLogs })
        XCTAssertTrue(crashEntry.limited)
        XCTAssertFalse(crashEntry.selectedByDefault)
        XCTAssertFalse(crashReport.completed)
    }

    /// Gate stage 8: an FD entry naming no targets is invalid,
    /// never cleaned with remaining 0.
    @MainActor
    func testCleanFDEmptySnapshotsIsNotCleaned() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let instance = try XCTUnwrap(enumeration.instances.first)
        let entry = CacheScanEntry(
            id: "cache:\(instance.id)", kind: .appCacheAndTemp,
            instanceID: instance.id, bundleID: instance.bundleID,
            displayName: instance.displayName,
            containerPath: instance.dataContainerPath,
            containerIdentity: instance.dataIdentity,
            targetSnapshots: [],
            cacheLogicalBytes: 0, cacheAllocatedBytes: 0,
            tempLogicalBytes: 0, tempAllocatedBytes: 0,
            cacheKnown: true, tempKnown: true,
            limited: false, excluded: false,
            selectedByDefault: true)
        let result = await CacheScanner().cleanFD(
            appDataLease: lease, entries: [entry],
            exclusions: CacheExclusionPolicy())
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, [entry.id])
        XCTAssertNil(result.remainingAllocatedBytesByEntry[entry.id])
        await lease.close()
    }

    /// Gate stage 9: cleanFD must mirror plain clean's structural
    /// whitelist. An app entry naming only tmp (or tmp twice, or
    /// carrying a customRelativePath) reported cleaned while
    /// Library/Caches was never touched; a forged snapshot.path
    /// evaded the target-level exclusion check while the
    /// descriptor walk deleted by relative path.
    @MainActor
    func testCleanFDIncompleteAppSnapshotsIsNotCleaned()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let caches = container.appendingPathComponent("Library/Caches")
        let tmp = container.appendingPathComponent("tmp")
        try Data(repeating: 1, count: 64).write(
            to: caches.appendingPathComponent("blob.bin"))
        try Data(repeating: 2, count: 64).write(
            to: tmp.appendingPathComponent("scratch.bin"))
        let roots = AppContainerRoots(
            deviceID: "test", applicationDataRoot: root.path)
        let enumeration = try await CacheScanner.enumerateInstancesFD(
            appDataLease: lease, roots: roots)
        let scanner = CacheScanner()
        let report = await scanner.scanFD(
            appDataLease: lease,
            instances: enumeration.instances,
            exclusions: CacheExclusionPolicy(),
            minimumDisplayBytes: 0)
        let entry = try XCTUnwrap(report.entries.first)
        let tmpSnapshot = try XCTUnwrap(entry.targetSnapshots.first {
            $0.relativePath == "tmp"
        })
        func forged(
            snapshots: [CacheTargetSnapshot],
            customRelativePath: String? = nil
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: entry.id, kind: .appCacheAndTemp,
                instanceID: entry.instanceID,
                bundleID: entry.bundleID,
                displayName: entry.displayName,
                containerPath: entry.containerPath,
                containerIdentity: entry.containerIdentity,
                targetSnapshots: snapshots,
                cacheLogicalBytes: entry.cacheLogicalBytes,
                cacheAllocatedBytes: entry.cacheAllocatedBytes,
                tempLogicalBytes: entry.tempLogicalBytes,
                tempAllocatedBytes: entry.tempAllocatedBytes,
                cacheKnown: true, tempKnown: true,
                limited: false, excluded: false,
                selectedByDefault: true,
                customRelativePath: customRelativePath)
        }
        // Forged snapshot.path: tmp must not purge by relative
        // path behind a path the exclusion check never saw.
        let forgedPath = CacheTargetSnapshot(
            path: container.appendingPathComponent("Documents").path,
            relativePath: "tmp", existed: tmpSnapshot.existed,
            identityKnown: tmpSnapshot.identityKnown,
            device: tmpSnapshot.device, inode: tmpSnapshot.inode,
            fileTypeMode: tmpSnapshot.fileTypeMode)
        var result = await scanner.cleanFD(
            appDataLease: lease,
            entries: [forged(snapshots: entry.targetSnapshots.map {
                $0.relativePath == "tmp" ? forgedPath : $0
            })],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: tmp.appendingPathComponent("scratch.bin").path),
            "forged snapshot.path must not purge tmp")
        // Only tmp named: tmp may clean per-target, but the
        // entry is not cleaned and no residual total is claimed
        // for the unnamed Library/Caches.
        result = await scanner.cleanFD(
            appDataLease: lease,
            entries: [forged(snapshots: [tmpSnapshot])],
            exclusions: CacheExclusionPolicy(),
            scannedAt: report.scannedAt)
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty,
                      "tmp-only entry is not a cleaned app entry")
        XCTAssertFalse(result.failures.isEmpty)
        XCTAssertNil(result.remainingAllocatedBytesByEntry[entry.id])
        // Duplicate tmp and a stray customRelativePath are
        // structural failures too, never cleaned.
        for variant in [
            forged(snapshots: [tmpSnapshot, tmpSnapshot]),
            forged(snapshots: entry.targetSnapshots,
                   customRelativePath: "Documents/keep")
        ] {
            result = await scanner.cleanFD(
                appDataLease: lease, entries: [variant],
                exclusions: CacheExclusionPolicy(),
                scannedAt: report.scannedAt)
            XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
            XCTAssertFalse(result.failures.isEmpty)
            XCTAssertNil(
                result.remainingAllocatedBytesByEntry[entry.id])
        }
        await lease.close()
    }

    /// Gate stage 9: a crash-log entry naming extra snapshots
    /// (or a non-CrashReporter path) is invalid, never cleaned
    /// on its first snapshot alone.
    @MainActor
    func testCleanFDCrashLogsExtraSnapshotIsInvalid() async throws {
        let (root, _, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let snapshot = CacheTargetSnapshot(
            path: AppCrashLogLocation.directoryPath,
            relativePath: nil, existed: true, identityKnown: true,
            device: 1, inode: 2, fileTypeMode: 0)
        let entry = CacheScanEntry(
            id: "crash-logs", kind: .crashLogs, instanceID: nil,
            bundleID: nil, displayName: "Crash Logs",
            containerPath: AppCrashLogLocation.directoryPath,
            containerIdentity: ContainerFileIdentity(
                device: 1, inode: 2, mode: 0,
                canonicalPath: AppCrashLogLocation.directoryPath),
            targetSnapshots: [snapshot, snapshot],
            cacheLogicalBytes: 10, cacheAllocatedBytes: 10,
            tempLogicalBytes: 0, tempAllocatedBytes: 0,
            cacheKnown: true, tempKnown: true,
            limited: false, excluded: false,
            selectedByDefault: true)
        let result = await CacheScanner().cleanFD(
            appDataLease: lease, crashLogLease: lease,
            entries: [entry], exclusions: CacheExclusionPolicy())
        XCTAssertTrue(result.cleanedEntryIDs.isEmpty)
        XCTAssertEqual(result.skippedInvalidIDs, [entry.id])
        await lease.close()
    }

    /// Gate stage 51: the group reread keyed the staged
    /// listing by the descriptor's group spelling while
    /// restoredGroups carry the on-disk spelling the plan
    /// normalized to (stage 40) — a case-variant group
    /// pref restored correctly and still read mismatched/
    /// unverified.
    func testRestoreCaseVariantGroupPrefVerified()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "RestoreCaseVariantGroup")
        defer { harness.cleanup() }
        let fm = FileManager.default
        let groupURL = harness.root.appendingPathComponent(
            "Containers/Shared/AppGroup/UUID-GROUP",
            isDirectory: true)
        try fm.createDirectory(
            at: groupURL, withIntermediateDirectories: true)
        try AppToolboxHarness.writeContainerMetadata(
            bundleID: "group.com.example.fixture",
            at: groupURL)
        let dir = harness.root.appendingPathComponent(
            "unpacked.adbk", isDirectory: true)
        for sub in ["\(harness.bundleID)/Documents",
                    "___groups___"] {
            try fm.createDirectory(
                at: dir.appendingPathComponent(
                    sub, isDirectory: true),
                withIntermediateDirectories: true)
        }
        try PropertyListSerialization.data(
            fromPropertyList: ["id": harness.bundleID],
            format: .xml, options: 0)
            .write(to: dir.appendingPathComponent(
                "Binfo.plist"))
        try Data("restored".utf8).write(
            to: dir.appendingPathComponent(
                "\(harness.bundleID)/Documents/restored.txt"))
        try Data("group-pref".utf8).write(
            to: dir.appendingPathComponent(
                "___groups___/GROUP.COM.EXAMPLE.FIXTURE.PLIST"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let plan = try await harness.service.planRestore(
            session: session,
            request: AppRestorePlanRequest(
                backupURL: dir, target: instance))
        let receipt = try await harness.service
            .executeRestore(session: session, plan: plan)
        await harness.service.releaseSession(session)
        XCTAssertEqual(
            receipt.verifiedGroups,
            ["group.com.example.fixture"],
            "\(receipt.mismatchedGroups) \(receipt.result.warnings)")
        XCTAssertTrue(receipt.mismatchedGroups.isEmpty)
        XCTAssertTrue(
            receipt.isFullyVerified,
            "\(receipt.result.warnings)")
    }

    /// Gate stage 51: the export suggested name is one
    /// path component — slashes in it wrote the archive
    /// outside the export root.
    func testExportSuggestedNameCannotEscapeExportRoot()
        throws
    {
        let harness = try AppToolboxHarness(
            name: "ExportNameEscape", withProvider: false)
        defer { harness.cleanup() }
        let dir = harness.root.appendingPathComponent(
            "export-src", isDirectory: true)
        try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        try Data("x".utf8).write(
            to: dir.appendingPathComponent("a.txt"))
        let exported = try harness.service.exportArchive(
            from: dir, format: .zip,
            suggestedName: "../../evil")
        XCTAssertEqual(
            exported.archiveURL.deletingLastPathComponent()
                .standardizedFileURL,
            harness.service.exportRootURL
                .standardizedFileURL)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: exported.archiveURL.path))
    }

    /// Gate stage 51: a scoped rescan that found every
    /// container it named is not polluted by another
    /// container's unreadable identity (stage-34/35
    /// guests rule) — full scan stays incomplete, scoped
    /// completes, so a scoped clean can read verified.
    @MainActor
    func testScopedRescanNotPollutedByUnreadableIdentityFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        // Identity-unreadable container beside the fixture.
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent(UUID().uuidString),
            withIntermediateDirectories: true)
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            appDataLease: lease)
        let service = try makeFDService(
            root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()
        let scan = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        XCTAssertFalse(scan.report.completed,
                       "unreadable identity is not a completed full scan")
        XCTAssertGreaterThanOrEqual(
            scan.report.limitedContainers, 1)
        let instance = try XCTUnwrap(scan.instances.first {
            $0.bundleID == "com.example.fdapp"
        })
        let scoped = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [instance.id]))
        XCTAssertTrue(scoped.report.completed,
                      "\(scoped.report.notes)")
        XCTAssertEqual(scoped.report.limitedContainers, 0)
        // A scoped container that itself went missing may
        // be the unreadable one: remainder counts again.
        let missing = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: ["native:com.example.gone:/x"]))
        XCTAssertFalse(missing.report.completed)
        // Gate stage 4 (L2): a scoped rescan that finds the
        // unknown container itself (plus a missing target)
        // counts it once — its limited row — not again in
        // the scoped-missing remainder.
        let unknown = try XCTUnwrap(scan.instances.first {
            $0.metadataSource == .directoryName
        })
        let scopedUnknown = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [
                    unknown.id, "native:com.example.gone:/x"
                ]))
        XCTAssertFalse(scopedUnknown.report.completed)
        XCTAssertEqual(
            scopedUnknown.report.limitedContainers, 1,
            "\(scopedUnknown.report.notes)")
        await lease.close()
    }
    /// Gate stage 52: a scoped rescan naming a LiveContainer
    /// guest can never find it in the native-only FD
    /// enumeration, so suppressing the guests remainder
    /// unconditionally read it completed/empty over a guest
    /// nobody checked (the stage-51 missing-scoped rule,
    /// for guests). A scoped native container that is found
    /// stays unpolluted.
    @MainActor
    func testScopedGuestRescanNotCompletedFD()
        async throws
    {
        let (root, container, lease) = try makeFDfixture(
            bundleID: "com.example.LiveContainer")
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        try Data(repeating: 1, count: 4096).write(
            to: container.appendingPathComponent(
                "Library/Caches/blob.bin"))
        let provider = FixtureAppRootAccessProvider(
            roots: AppContainerRoots(
                deviceID: "test", applicationDataRoot: root.path),
            appDataLease: lease)
        let service = try makeFDService(
            root: root, provider: provider)
        let session = try await service.makeAuthorizedSession()
        let scan = try await service.scanCaches(
            session: session, request: AppCacheScanRequest())
        let host = try XCTUnwrap(scan.instances.first)
        let scopedHost = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [host.id]))
        XCTAssertTrue(scopedHost.report.completed,
                      "\(scopedHost.report.notes)")
        let scopedGuest = try await service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [
                    "livecontainer:test:host:\(UUID().uuidString)"
                        + ":application:com.example.guest"
                ]))
        XCTAssertFalse(scopedGuest.report.completed,
                       "guest never checked is not completed")
        XCTAssertGreaterThanOrEqual(
            scopedGuest.report.limitedContainers, 1)
        await lease.close()
    }

    /// Gate stage 52: plain-route mirror — a scoped guest
    /// that went missing may be the unreadable guest, so
    /// the remainder counts again; the found host stays
    /// unpolluted.
    @MainActor
    func testScopedGuestRescanNotCompletedPlain()
        async throws
    {
        let harness = try AppToolboxHarness(
            name: "ScopedGuestPlain",
            bundleID: "com.example.LiveContainer")
        defer { harness.cleanup() }
        let guest = harness.containerURL.appendingPathComponent(
            "Documents/Data/Application/\(UUID().uuidString)",
            isDirectory: true)
        try FileManager.default.createDirectory(
            at: guest.appendingPathComponent(
                "Library/Caches", isDirectory: true),
            withIntermediateDirectories: true)
        try Data("not a plist".utf8).write(
            to: guest.appendingPathComponent(
                "LCContainerInfo.plist"))
        let session = try await harness.service
            .makeAuthorizedSession()
        let scan = try await harness.service.scanCaches(
            session: session, request: AppCacheScanRequest())
        let host = try XCTUnwrap(scan.instances.first)
        let scopedHost = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [host.id]))
        XCTAssertTrue(scopedHost.report.completed,
                      "\(scopedHost.report.notes)")
        let scopedGuest = try await harness.service.scanCaches(
            session: session,
            request: AppCacheScanRequest(
                onlyInstanceIDs: [
                    "livecontainer:test:host:\(UUID().uuidString)"
                        + ":application:com.example.guest"
                ]))
        XCTAssertFalse(scopedGuest.report.completed,
                       "missing guest may be the unreadable one")
        XCTAssertGreaterThanOrEqual(
            scopedGuest.report.limitedContainers, 1)
    }

    /// Gate stage 52: a case-variant container metadata
    /// filename is the same APFS file the plain resolver
    /// opens; the FD enumeration's exact list match counted
    /// the container identity-unreadable forever.
    @MainActor
    func testFDEnumerationCaseVariantMetadataName()
        async throws
    {
        let (root, container, lease) = try makeFDfixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await lease.scheduleExpiry()
        let fm = FileManager.default
        try fm.moveItem(
            at: container.appendingPathComponent(
                ".com.apple.mobile_container_manager"
                    + ".metadata.plist"),
            to: container.appendingPathComponent(
                ".COM.APPLE.MOBILE_CONTAINER_MANAGER"
                    + ".METADATA.PLIST"))
        let enumeration = try await CacheScanner
            .enumerateInstancesFD(
                appDataLease: lease,
                roots: AppContainerRoots(
                    deviceID: "test",
                    applicationDataRoot: root.path))
        XCTAssertEqual(enumeration.instances.count, 1)
        XCTAssertEqual(
            enumeration.instances.first?.bundleID,
            "com.example.fdapp")
        XCTAssertEqual(enumeration.identityUnreadable, 0)
        await lease.close()
    }

    /// Gate stage 52: a mismatched group makes the restore
    /// partial; the verdict text must name it instead of
    /// reading as an unexplained partial over verified parts.
    @MainActor
    func testPartialRestoreMessageNamesMismatchedGroups() {
        let receipt = AppRestoreExecutionReceipt(
            result: AppRestoreExecutionResult(
                transactionID: UUID(),
                restoredParts: ["Documents"],
                purgedParts: [],
                restoredGroups: ["group.com.example.fixture"],
                safetyBackupPath: nil,
                safetyBackupKept: false,
                rolledBack: false,
                journalCleared: true),
            verifiedParts: ["Documents"],
            mismatchedGroups: ["group.com.example.fixture"],
            postRestoreIdentityVerified: true,
            rereadComplete: true)
        XCTAssertFalse(receipt.isFullyVerified)
        let message = DataBackupViewModel
            .partialRestoreMessage(receipt)
        XCTAssertTrue(
            message.contains("group.com.example.fixture"),
            message)
    }

    /// Gate stage 53: a journal-clear failure after commit
    /// made the receipt partial with no named cause (parts
    /// verified, warnings empty). It is a post-commit
    /// bookkeeping warning like the ledger/safety ones, so
    /// UI and intent surfaces name it.
    @MainActor
    func testJournalClearFailureIsNamedWarning()
        async throws
    {
        actor RemoveFailingJournalStore:
            AppTransactionJournalProtocol
        {
            struct Boom: Error {}
            private let inner: FileAppRestoreJournalStore
            init(directoryURL: URL) {
                inner = FileAppRestoreJournalStore(
                    directoryURL: directoryURL)
            }
            func saveRestoreJournal(
                _ journal: AppRestoreJournal
            ) async throws -> Bool {
                try await inner.saveRestoreJournal(journal)
            }
            func loadActiveRestoreJournal() async throws
                -> AppRestoreJournal?
            {
                try await inner.loadActiveRestoreJournal()
            }
            func removeActiveRestoreJournal() async throws {
                throw Boom()
            }
            func setAsideUnreadableJournal(
                reason: String
            ) async throws -> URL? {
                try await inner.setAsideUnreadableJournal(
                    reason: reason)
            }
            func syncWriteTransaction(
                _ journal: WriteTransactionJournal
            ) async throws {
                try await inner.syncWriteTransaction(journal)
            }
        }
        let harness = try AppToolboxHarness(
            name: "JournalClearFail")
        defer { harness.cleanup() }
        let session = try await harness.service
            .makeAuthorizedSession()
        let instance = try XCTUnwrap(
            try session.resolver.resolveAllInstances().first)
        let source = try harness.makeNativeBackupDirectory()
        let planner = RestorePlanner(
            resolver: session.resolver,
            journalStore: RemoveFailingJournalStore(
                directoryURL: harness.root),
            backupRootURL: harness.service.backupRootURL,
            stagingParentURL: harness.service.stagingRootURL)
        let plan = try await planner.planRestore(
            backupURL: source, target: instance)
        let result = try await planner.executeRestore(
            plan: plan)
        await harness.service.releaseSession(session)
        XCTAssertFalse(result.rolledBack)
        XCTAssertFalse(result.journalCleared)
        XCTAssertTrue(result.warnings.contains {
            $0.contains("journal could not be cleared")
        }, "\(result.warnings)")
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: harness.containerURL
                .appendingPathComponent(
                    "Documents/restored.txt").path))
    }

    /// Gate stage 53: an incomplete rescan made the intent
    /// clean partial while its notes were dropped — the
    /// Shortcuts error named no cause. Rescan notes are
    /// part of the partial verdict text. Rescan-only
    /// partial copy aligns with the cleaner UI: freed
    /// bytes plus the rescan note, never "0 entries could
    /// not be completed"; with no note, the missing
    /// confirmation is named instead.
    func testIntentCleanPartialNamesRescanNotes() {
        let outcome = AppCacheCleanOutcome(
            result: CacheCleanResult(
                deletedLogicalBytes: 10,
                deletedAllocatedBytes: 10,
                deletedItemCount: 1,
                cleanedEntryIDs: ["app"],
                skippedExcludedIDs: [],
                skippedInvalidIDs: [],
                failures: [],
                cancelled: false),
            rescan: CacheScanReport(
                entries: [], checkedContainers: 1,
                limitedContainers: 1, excludedCount: 0,
                totalReclaimableLogicalBytes: 0,
                totalReclaimableAllocatedBytes: 0,
                completed: false, cancelled: false,
                notes: ["identity unreadable note"]))
        XCTAssertFalse(outcome.isFullyCleaned)
        XCTAssertThrowsError(
            try AppToolboxIntentBackend
                .requireFullyCleaned(outcome)
        ) { error in
            XCTAssertTrue(
                "\(error)".contains(
                    "identity unreadable note"),
                "\(error)")
            XCTAssertTrue(
                "\(error)".contains("freed 10 bytes"),
                "\(error)")
            XCTAssertFalse(
                "\(error)".contains("0 entr"),
                "rescan-only partial must not count 0 entries: \(error)")
        }

        // Rescan failed with no note to name: the missing
        // confirmation is the cause, still no 0 entries.
        let rescanFailed = AppCacheCleanOutcome(
            result: outcome.result,
            rescan: CacheScanReport(
                entries: [], checkedContainers: 0,
                limitedContainers: 0, excludedCount: 0,
                totalReclaimableLogicalBytes: 0,
                totalReclaimableAllocatedBytes: 0,
                completed: false, cancelled: false),
            rescanFailed: true)
        XCTAssertFalse(rescanFailed.isFullyCleaned)
        XCTAssertThrowsError(
            try AppToolboxIntentBackend
                .requireFullyCleaned(rescanFailed)
        ) { error in
            XCTAssertTrue(
                "\(error)".contains(
                    "post-clean rescan failed"),
                "\(error)")
            XCTAssertFalse(
                "\(error)".contains("0 entr"),
                "\(error)")
        }

        // A genuinely uncompleted entry still counts, even
        // with no failure reason to append (excluded skip).
        let excludedOnly = AppCacheCleanOutcome(
            result: CacheCleanResult(
                deletedLogicalBytes: 10,
                deletedAllocatedBytes: 10,
                deletedItemCount: 1,
                cleanedEntryIDs: ["app"],
                skippedExcludedIDs: ["kept"],
                skippedInvalidIDs: [],
                failures: [],
                cancelled: false),
            rescan: CacheScanReport(
                entries: [], checkedContainers: 1,
                limitedContainers: 0, excludedCount: 1,
                totalReclaimableLogicalBytes: 0,
                totalReclaimableAllocatedBytes: 0,
                completed: true, cancelled: false))
        XCTAssertFalse(excludedOnly.isFullyCleaned)
        XCTAssertThrowsError(
            try AppToolboxIntentBackend
                .requireFullyCleaned(excludedOnly)
        ) { error in
            XCTAssertTrue(
                "\(error)".contains(
                    "1 entry could not be completed"),
                "\(error)")
        }
    }

}
