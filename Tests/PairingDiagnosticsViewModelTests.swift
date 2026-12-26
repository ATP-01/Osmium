import Foundation
import XCTest
@testable import Osmium

private final class UnavailableDeviceConsoleBackend: DeviceConsoleBackend {
    let isAvailable = false

    func setTargetHosts(_ hosts: [String]) {}
    func clearTargetHosts() {}
    func beginSession() -> UInt64 { 0 }
    func cancelSession(generation: UInt64) {}

    func runPairing(
        generation: UInt64,
        bindAddr: String,
        port: UInt16,
        name: String,
        model: String,
        outPath: String,
        altIRKHex: String,
        ready: @escaping @Sendable (_ serviceID: String, _ port: UInt16, _ txt: [String: String]) -> Void,
        pin: @escaping @Sendable (_ pin: String) -> Void
    ) async throws -> DevicePairingOutcome {
        throw DeviceConsoleError.unavailable
    }

    func runSyslog(
        generation: UInt64,
        pairingPath: String,
        line: @escaping @Sendable (_ line: String) -> Void
    ) async throws {
        throw DeviceConsoleError.unavailable
    }
}

@MainActor
private final class RecoveryScanProbe {
    private(set) var count = 0

    var succeeds = true

    func run() -> Bool {
        count += 1
        return succeeds
    }
}

final class PairingDiagnosticsViewModelTests: XCTestCase {
    private var tempRoot: URL!
    private var documentsRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumPairingTests-\(UUID().uuidString)", isDirectory: true)
        documentsRoot = tempRoot.appendingPathComponent("Documents", isDirectory: true)
        try FileManager.default.createDirectory(at: documentsRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        tempRoot = nil
        documentsRoot = nil
        try super.tearDownWithError()
    }

    @MainActor
    func testUnavailableBackendProducesVisibleFailure() async {
        let session = makeSession()
        let model = PairingDiagnosticsViewModel(session: session, documentsRootURL: documentsRoot)
        await model.load()
        XCTAssertFalse(model.backendAvailable)

        await model.beginPairing()

        XCTAssertEqual(model.state, .failed(DeviceConsoleError.unavailable.localizedDescription))
        XCTAssertNil(model.actionError, "Failure must not be duplicated as actionError")
        XCTAssertEqual(model.sessionMessage, DeviceConsoleError.unavailable.localizedDescription)
        XCTAssertNil(model.actionMessage)
        XCTAssertFalse(model.isPairingActionRunning)
    }

    func testNativeBackendAvailabilityMatchesBuildLinkage() {
        // CI builds and links GXDeviceConsole.xcframework and defines
        // GXDEVICECONSOLE, so the shipped backend must report available.
        // A build without the native library reports unavailable honestly.
        #if GXDEVICECONSOLE
        XCTAssertTrue(NativeDeviceConsoleBackend().isAvailable)
        #else
        XCTAssertFalse(NativeDeviceConsoleBackend().isAvailable)
        #endif
    }

    @MainActor
    func testClassicPairingImportRemoveAndForgetAreReread() async throws {
        let session = makeSession()
        let model = PairingDiagnosticsViewModel(session: session, documentsRootURL: documentsRoot)
        let source = try makeClassicPairing()

        await model.importClassicPairing(from: source)
        XCTAssertNil(model.actionError)
        XCTAssertTrue(model.hasClassicPairing)
        XCTAssertEqual(model.state, .paired(nil))
        let importedPath = await session.currentPairingPath()
        XCTAssertNotNil(importedPath)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(importedPath)))

        await model.removeClassicPairing()
        XCTAssertNil(model.actionError)
        XCTAssertFalse(model.hasClassicPairing)
        XCTAssertEqual(model.state, .idle)
        XCTAssertNil(model.sessionMessage)

        await model.importClassicPairing(from: source)
        await model.forgetPairing()
        XCTAssertNil(model.actionError)
        XCTAssertFalse(model.hasClassicPairing)
        XCTAssertEqual(model.state, .idle)
        let remainingPath = await session.currentPairingPath()
        XCTAssertNil(remainingPath)
    }

    @MainActor
    func testInvalidClassicPairingDoesNotReportSuccess() async throws {
        let session = makeSession()
        let model = PairingDiagnosticsViewModel(session: session, documentsRootURL: documentsRoot)
        let source = tempRoot.appendingPathComponent("Invalid.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: ["HostID": "host-only"],
            format: .binary,
            options: 0
        )
        try data.write(to: source)

        await model.importClassicPairing(from: source)

        XCTAssertNotNil(model.actionError)
        XCTAssertNil(model.actionMessage)
        XCTAssertFalse(model.hasClassicPairing)
        XCTAssertEqual(model.state, .idle)
    }

    @MainActor
    func testLocalChecksWriteRereadDeleteAndRunRecovery() async throws {
        let recovery = RecoveryScanProbe()
        let model = PairingDiagnosticsViewModel(
            session: makeSession(),
            documentsRootURL: documentsRoot,
            runRecoveryScan: { recovery.run() }
        )

        await model.runLocalChecks()

        XCTAssertEqual(model.documentsWritable, true)
        XCTAssertNil(model.localCheckError)
        XCTAssertNotNil(model.lastCheckDate)
        XCTAssertEqual(recovery.count, 1)
        XCTAssertEqual(model.recoveryScanState, .completed)
        let remainingProbes = try FileManager.default.contentsOfDirectory(atPath: documentsRoot.path)
            .filter { $0.hasPrefix(".osmium-diagnostics-") }
        XCTAssertTrue(remainingProbes.isEmpty)
    }

    @MainActor
    func testLocalChecksReportDocumentsFailureAndStillRunRecovery() async throws {
        let fileInsteadOfDirectory = tempRoot.appendingPathComponent("BlockedDocuments")
        try Data("not a directory".utf8).write(to: fileInsteadOfDirectory)
        let recovery = RecoveryScanProbe()
        let model = PairingDiagnosticsViewModel(
            session: makeSession(),
            documentsRootURL: fileInsteadOfDirectory,
            runRecoveryScan: { recovery.run() }
        )

        await model.runLocalChecks()

        XCTAssertEqual(model.documentsWritable, false)
        XCTAssertNotNil(model.localCheckError)
        XCTAssertNotNil(model.lastCheckDate)
        XCTAssertEqual(recovery.count, 1)
    }

    @MainActor
    func testLocalChecksMarkFailedRecoveryScanNotCompleted() async throws {
        let recovery = RecoveryScanProbe()
        recovery.succeeds = false
        let model = PairingDiagnosticsViewModel(
            session: makeSession(),
            documentsRootURL: documentsRoot,
            runRecoveryScan: { recovery.run() }
        )

        await model.runLocalChecks()

        XCTAssertEqual(model.recoveryScanState, .failed)
        XCTAssertNotNil(model.localCheckError)
    }

    func testClassicImportFailureKeepsPreviousFile() async throws {
        let store = DevicePairingStore(
            directory: tempRoot.appendingPathComponent("Pairing", isDirectory: true),
            device: "test-device"
        )
        let good = try makeClassicPairing()
        try store.importClassic(from: good)
        let installed = try Data(contentsOf: URL(fileURLWithPath: store.importedClassicPath))

        let bad = tempRoot.appendingPathComponent("Bad.plist")
        try Data("not a plist".utf8).write(to: bad)
        XCTAssertThrowsError(try store.importClassic(from: bad))
        XCTAssertEqual(
            try Data(contentsOf: URL(fileURLWithPath: store.importedClassicPath)),
            installed
        )

        try store.removeImportedClassic()
        XCTAssertFalse(store.hasImportedClassic())
        // Removing an absent classic file is not an error.
        try store.removeImportedClassic()
    }

    private func makeSession() -> DevicePairingSession {
        DevicePairingSession(
            console: DeviceConsole(backend: UnavailableDeviceConsoleBackend()),
            store: DevicePairingStore(
                directory: tempRoot.appendingPathComponent("Pairing", isDirectory: true),
                device: "test-device"
            )
        )
    }

    private func makeClassicPairing() throws -> URL {
        let source = tempRoot.appendingPathComponent("Classic.plist")
        let data = try PropertyListSerialization.data(
            fromPropertyList: [
                "HostID": "host-id",
                "HostCertificate": Data([1, 2, 3]),
                "RootCertificate": Data([4, 5, 6])
            ],
            format: .binary,
            options: 0
        )
        try data.write(to: source)
        return source
    }
}
