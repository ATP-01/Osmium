import Foundation
import XCTest
@testable import Osmium

final class ConnectivityDiagnosticsTests: XCTestCase {
    private var tempRoot: URL!
    private var paths: StoragePaths!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumDiagnosticsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        paths = StoragePaths(rootDirectory: tempRoot.appendingPathComponent("State", isDirectory: true))
        try paths.ensureDirectoriesExist()
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        paths = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testProbeConfigurationApplyPersistsAndRereads() async throws {
        let suiteName = "OsmiumDiagnosticsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = makeModel(defaults: defaults)
        await model.load()

        model.draftConfiguration.loopbackHost = "10.7.0.1"
        model.draftConfiguration.customTCPHost = "example.com"
        model.draftConfiguration.customTCPPort = 443
        model.draftConfiguration.localSocksPort = 1080
        model.applyConfiguration()

        XCTAssertNil(model.configurationError)
        XCTAssertTrue(model.didVerifyConfiguration)
        XCTAssertFalse(model.hasModifiedConfiguration)
        XCTAssertEqual(model.storedConfiguration, model.draftConfiguration)
        XCTAssertNotNil(defaults.data(forKey: "Osmium.Connectivity.ProbeConfiguration"))

        let reloaded = makeModel(defaults: defaults)
        await reloaded.load()
        XCTAssertEqual(reloaded.storedConfiguration, model.storedConfiguration)

        reloaded.draftConfiguration.customTCPPort = 70_000
        reloaded.applyConfiguration()
        XCTAssertNotNil(reloaded.configurationError)
        XCTAssertEqual(reloaded.storedConfiguration, model.storedConfiguration)
    }

    func testUnixSelfTestReportsReachedAndCleansSocket() async throws {
        let candidate = ConnectivityProbeCatalog.matrix(configuration: .empty)
            .descriptor(id: "control.selftest.unix")
        let descriptor = try XCTUnwrap(candidate)

        let scratchDirectory = tempRoot.appendingPathComponent(
            String(repeating: "a", count: 120),
            isDirectory: true
        )
        let result = await ConnectivityProbeCatalog.run(
            descriptor: descriptor,
            configuration: .empty,
            scratchDirectory: scratchDirectory
        )

        XCTAssertEqual(result.state, .reached, result.detail ?? "")
        if case .completed = result.cleanup {} else {
            XCTFail("Expected completed cleanup, got \(result.cleanup)")
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: scratchDirectory.path)
        XCTAssertFalse(names.contains { $0.hasSuffix(".sock") })
    }

    func testMachProbesAreUnavailableAndExcludedFromRunnable() async throws {
        let matrix = ConnectivityProbeCatalog.matrix(configuration: .empty)
        let runnable = matrix.runnableIDs(configuration: .empty)
        let mach = matrix.descriptors(in: .mach)
        XCTAssertEqual(mach.count, 4)
        for descriptor in mach {
            XCTAssertFalse(runnable.contains(descriptor.id), descriptor.id)
            let result = await ConnectivityProbeCatalog.run(
                descriptor: descriptor,
                configuration: .empty,
                scratchDirectory: tempRoot
            )
            XCTAssertEqual(result.state, .unavailable, descriptor.id)
        }
    }

    func testSignatureCheckUsesInjectedEvidence() async {
        let report = ConnectivitySignatureReport(
            bundleIdentifier: "atp01.osmium",
            teamIdentifier: "TEAM",
            isAdHoc: true,
            hasCodeSignature: true
        )
        let engine = makeEngine(signatureReport: report)

        let result = await engine.runCheck(.signature)

        XCTAssertEqual(result.state, .passed)
        XCTAssertTrue(result.evidence.contains("bundle=atp01.osmium"))
        XCTAssertTrue(result.evidence.contains("team=TEAM"))
        XCTAssertNotNil(result.finishedAt)
    }

    func testSessionLogRedactsSecretsAndReloadsFromDisk() async throws {
        let directory = tempRoot.appendingPathComponent("Logs", isDirectory: true)
        let log = ConnectivitySessionLog(directory: directory)
        await log.append(
            "pin=123456 token=abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ1234567890 /private/var/mobile/Library/SpringBoard",
            category: "test",
            level: .warning
        )

        let text = await log.plainText()
        XCTAssertFalse(text.contains("123456"))
        XCTAssertFalse(text.contains("abcdefghijklmnopqrstuvwxyz"))
        XCTAssertFalse(text.contains("/private/var/mobile"))
        XCTAssertTrue(text.contains("[redacted]"))

        let reloaded = ConnectivitySessionLog(directory: directory)
        let entries = await reloaded.allEntries()
        XCTAssertEqual(entries.count, 1)
        XCTAssertEqual(entries.first?.level, .warning)

        try await reloaded.clear()
        let cleared = ConnectivitySessionLog(directory: directory)
        let clearedEntries = await cleared.allEntries()
        XCTAssertTrue(clearedEntries.isEmpty)
    }

    @MainActor
    func testConsoleWithoutPairingDoesNotStart() async throws {
        let suiteName = "OsmiumDiagnosticsTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let model = makeModel(defaults: defaults)
        await model.load()

        await model.startConsole()

        XCTAssertEqual(
            model.actionError,
            NSLocalizedString("diagnostics.console.pairing_missing", comment: "")
        )
        XCTAssertFalse(model.consoleSnapshot.state.isRunning)
        XCTAssertNil(model.actionMessage)
    }

    private func makeEngine(
        signatureReport: ConnectivitySignatureReport,
        sessionLog: ConnectivitySessionLog? = nil
    ) -> ConnectivityDiagnosticsEngine {
        let log = sessionLog ?? ConnectivitySessionLog(
            directory: tempRoot.appendingPathComponent("EngineLogs", isDirectory: true)
        )
        return ConnectivityDiagnosticsEngine(
            environment: ConnectivityDiagnosticsEnvironment(
                documentsRootURL: tempRoot,
                scratchDirectory: tempRoot,
                storagePaths: paths,
                versionStore: JSONVersionStore(paths: paths),
                journalStore: JSONJournalStore(paths: paths),
                blobStore: JSONBlobStore(paths: paths),
                sessionLog: log,
                signatureInspector: { _ in signatureReport }
            )
        )
    }

    @MainActor
    private func makeModel(defaults: UserDefaults) -> ConnectivityDiagnosticsViewModel {
        let log = ConnectivitySessionLog(
            directory: tempRoot.appendingPathComponent("ModelLogs", isDirectory: true)
        )
        let captureStore = CaptureStore(
            storageDirectory: tempRoot.appendingPathComponent("CapturedSounds", isDirectory: true),
            deviceID: "test-device"
        )
        return ConnectivityDiagnosticsViewModel(
            engine: makeEngine(
                signatureReport: ConnectivitySignatureReport(hasCodeSignature: true),
                sessionLog: log
            ),
            consoleController: ConnectivityConsoleController(
                captureStore: captureStore,
                sessionLog: log
            ),
            sessionLog: log,
            pairingSession: DevicePairingSession(
                store: DevicePairingStore(
                    directory: tempRoot.appendingPathComponent("Pairing", isDirectory: true),
                    device: "test-device"
                )
            ),
            defaults: defaults
        )
    }
}
