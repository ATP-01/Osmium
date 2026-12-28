import Foundation
import XCTest
@testable import Osmium

/// Serves every target from a real temporary directory through the real
/// `DirectoryWorkspace` lease, or fails acquisition on demand so probe
/// honesty can be pinned without a device capability.
private actor FileLocationsAccessSpy: SystemAccess {
    let root: URL
    let failure: SystemAccessError?
    let failingTargetNames: Set<String>
    let cancellingTargetNames: Set<String>
    let transientTargetNames: Set<String>
    let listFailingTargetNames: Set<String>
    let listFailureError: SystemAccessError
    let listFailureRootOnly: Bool
    let delay: Duration?
    private(set) var acquisitions: [String] = []
    private var failureOverride: SystemAccessError?

    func setFailureOverride(_ error: SystemAccessError?) { failureOverride = error }
    func acquisitionCount() -> Int { acquisitions.count }

    init(
        root: URL,
        failure: SystemAccessError? = nil,
        failingTargetNames: Set<String> = [],
        cancellingTargetNames: Set<String> = [],
        transientTargetNames: Set<String> = [],
        listFailingTargetNames: Set<String> = [],
        listFailureError: SystemAccessError = .permissionDenied,
        listFailureRootOnly: Bool = false,
        delay: Duration? = nil
    ) {
        self.root = root
        self.failure = failure
        self.failingTargetNames = failingTargetNames
        self.cancellingTargetNames = cancellingTargetNames
        self.transientTargetNames = transientTargetNames
        self.listFailingTargetNames = listFailingTargetNames
        self.listFailureError = listFailureError
        self.listFailureRootOnly = listFailureRootOnly
        self.delay = delay
    }

    func acquire(
        _ target: AccessTarget,
        directory: [String],
        actions: Set<AccessAction>,
        route: AccessRoute,
        timeout: Duration,
        lifetime: Duration
    ) async throws -> any AccessLease {
        let key = String(describing: target) + "/" + directory.joined(separator: "/")
        acquisitions.append(key)
        if let delay { try await Task.sleep(for: delay) }
        if cancellingTargetNames.contains(where: { key.contains($0) }) {
            throw CancellationError()
        }
        if let failureOverride { throw failureOverride }
        if let failure { throw failure }
        if failingTargetNames.contains(where: { key.contains($0) }) {
            throw SystemAccessError.permissionDenied
        }
        if transientTargetNames.contains(where: { key.contains($0) }) {
            throw SystemAccessError.acquisitionFailed(
                route: route, code: -2, reason: "daemon did not answer")
        }
        // The directories exist on device; materialize the requested
        // subdirectory inside the fixture root so the descriptor walk in
        // `DirectoryGrant` does not fail with ENOENT for leaf probes
        // (e.g. MobileGestalt under the SystemGroup ancestor grant) that
        // a granted device would list successfully.
        var servedDirectory = root
        for component in directory {
            try DirectoryGrant.validate(component)
            servedDirectory.appendPathComponent(component, isDirectory: true)
        }
        if !directory.isEmpty {
            try FileManager.default.createDirectory(
                at: servedDirectory,
                withIntermediateDirectories: true
            )
        }
        let grant = try DirectoryGrant(source: route, url: root, directory: directory)
        let lease = DirectoryWorkspace(grant: grant, actions: actions, lifetime: lifetime)
        await lease.scheduleExpiry()
        if (!listFailureRootOnly || directory.isEmpty),
            listFailingTargetNames.contains(where: { key.contains($0) }) {
            return ListFailingLease(wrapping: lease, error: listFailureError)
        }
        return lease
    }

    func release(_ lease: any AccessLease) async {
        await lease.close()
    }
}

/// Grant succeeds, listing the root is refused: the exact device
/// shape (2026-12-26) behind the banner false-denial.
private actor ListFailingLease: AccessLease {
    private let inner: DirectoryWorkspace
    private let error: SystemAccessError
    nonisolated var workspaceRootURL: URL { inner.workspaceRootURL }
    nonisolated var route: AccessRoute { inner.route }

    init(wrapping inner: DirectoryWorkspace, error: SystemAccessError) {
        self.inner = inner
        self.error = error
    }

    var isEnded: Bool { get async { await inner.isEnded } }
    var capabilities: [AccessAction: AccessCapability] {
        get async { await inner.capabilities }
    }
    func list() async throws -> [AccessEntry] {
        throw error
    }
    func read(_ name: String) async throws -> Data { try await inner.read(name) }
    func createDirectory(name: String) async throws {
        try await inner.createDirectory(name: name)
    }
    func close() async { await inner.close() }
    func childLease(directory: [String]) async throws -> any AccessLease {
        try await inner.childLease(directory: directory)
    }
    func atomicCreateExclusive(
        stagedRelativePath: String, targetRelativePath: String
    ) async throws {
        try await inner.atomicCreateExclusive(
            stagedRelativePath: stagedRelativePath,
            targetRelativePath: targetRelativePath)
    }
    nonisolated func validateRelativePath(_ relativePath: String) throws -> URL {
        try inner.validateRelativePath(relativePath)
    }
    func listValidationFiles() async throws -> [WorkspaceFileEntry] {
        try await inner.listValidationFiles()
    }
    func snapshot(relativePath: String) async throws -> FileSnapshot {
        try await inner.snapshot(relativePath: relativePath)
    }
    func readFileData(relativePath: String) async throws -> Data? {
        try await inner.readFileData(relativePath: relativePath)
    }
    func writeStagedFile(data: Data, transactionID: UUID) async throws -> String {
        try await inner.writeStagedFile(data: data, transactionID: transactionID)
    }
    func verifyStagedFile(
        stagedRelativePath: String
    ) async throws -> (sha256: String, bytes: Int64) {
        try await inner.verifyStagedFile(stagedRelativePath: stagedRelativePath)
    }
    func atomicReplace(
        stagedRelativePath: String, targetRelativePath: String
    ) async throws {
        try await inner.atomicReplace(
            stagedRelativePath: stagedRelativePath,
            targetRelativePath: targetRelativePath)
    }
    func removeTargetFile(relativePath: String) async throws {
        try await inner.removeTargetFile(relativePath: relativePath)
    }
    func removeStagedFile(stagedRelativePath: String) async {
        await inner.removeStagedFile(stagedRelativePath: stagedRelativePath)
    }
}

final class FileLocationsTests: XCTestCase {
    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("FileLocationsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    /// Wallet read evidence must never leak between tests
    /// through the real defaults: a granted round records
    /// it, and a later cancelled/transient round then
    /// reports Wallet previously-verified instead of
    /// unverified (count 4 vs 5, order-dependent).
    private func isolatedEvidenceDefaults() -> UserDefaults {
        let suite = "osmium.tests.filelocations.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock {
            UserDefaults(suiteName: suite)?
                .removePersistentDomain(forName: suite)
        }
        return defaults
    }

    func testCatalogListsDocumentsAndPrivilegedLocationsWithAbsolutePaths() throws {
        let documents = try makeTemporaryDirectory()
        let locations = FileLocationCatalog.locations(
            documentsRootURL: documents,
            appGroupIdentifier: "group.atp01.osmium",
            appGroupContainerURL: nil
        )

        XCTAssertEqual(locations.first?.id, "documents")
        XCTAssertEqual(locations.first?.displayPath, documents.path)
        XCTAssertEqual(locations.first?.access.isPrivileged, false)

        let privilegedPaths = locations.filter { $0.access.isPrivileged }
            .map(\.displayPath)
        XCTAssertTrue(privilegedPaths.contains("/private/var/mobile/Library"))
        XCTAssertTrue(privilegedPaths.contains("/private/var/mobile/Library/SpringBoard"))
        XCTAssertTrue(privilegedPaths.contains("/private/var/mobile/Library/Preferences"))
        XCTAssertTrue(
            privilegedPaths.contains("/private/var/mobile/Containers/Data/Application")
        )
        XCTAssertTrue(privilegedPaths.contains("/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache"))
        XCTAssertTrue(privilegedPaths.contains("/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles"))
        XCTAssertFalse(privilegedPaths.contains("/private/var/containers/Shared/SystemGroup"))
        XCTAssertTrue(privilegedPaths.contains("/private/var/mobile/Library/Passes/Cards"))
        for path in privilegedPaths {
            XCTAssertTrue(path.hasPrefix("/"), path)
        }
        // No App Group row is invented when the container does not resolve.
        XCTAssertFalse(locations.contains { $0.id == "own-app-group" })
        // 0.3.7: configuration profiles grant the leaf
        // ConfigurationProfiles directory (the Library-level
        // acquire was refused -5 on device).
        let profiles = try XCTUnwrap(locations.first {
            $0.id == "configuration-profiles-container"
        })
        XCTAssertEqual(
            profiles.openPath,
            "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.configurationprofiles/Library/ConfigurationProfiles")
    }

    /// 0.3.7 (Yuhao + audit G2/A4): privileged acquired+listed
    /// locations show green assumed-writable, except
    /// configuration profiles; a real unconfirmed write
    /// (unverified) stays grey, denied stays plain readable.
    func testWriteStateBadgePolicy() {
        XCTAssertEqual(
            LocationWriteState.verified.labelKey,
            "files.locations.probe.readable_writable")
        XCTAssertEqual(
            LocationWriteState.assumedWritable.labelKey,
            "files.locations.probe.readable_writable")
        XCTAssertTrue(
            LocationWriteState.assumedWritable.showsWritableBadge)
        XCTAssertEqual(
            LocationWriteState.unverified.labelKey,
            "files.locations.probe.readable_write_unverified")
        XCTAssertFalse(
            LocationWriteState.unverified.showsWritableBadge)
        XCTAssertEqual(
            LocationWriteState.readOnly.labelKey,
            "files.locations.probe.readable")
        XCTAssertFalse(LocationWriteState.readOnly.showsWritableBadge)
        // Explicit-flag policy: profiles never green
        // unverified (flag false), others assumed-writable.
        XCTAssertEqual(
            LocationWriteState.unverified
                .assumingWritable(allowed: true),
            .assumedWritable)
        XCTAssertEqual(
            LocationWriteState.unverified
                .assumingWritable(allowed: false),
            .unverified)
        XCTAssertEqual(
            LocationWriteState.readOnly
                .assumingWritable(allowed: true),
            .readOnly)
    }

    func testRequestMappingKeepsEachLocationOnItsOwnRoute() throws {
        let library = FileLocationAccess.privateDirectory(
            rootPath: "/private/var/mobile/Library"
        )
        let subdir = try PrivilegedDirectoryAccess.request(
            access: library,
            path: "/private/var/mobile/Library/SpringBoard",
            route: .hotd0g
        )
        guard case .privateDirectory(let path) = subdir.target else {
            return XCTFail("expected privateDirectory target")
        }
        // Leaf directories are granted at their ancestor root and reached
        // by relative components, never by consuming a leaf extension.
        XCTAssertEqual(path, "/private/var/mobile/Library")
        XCTAssertEqual(subdir.directory, ["SpringBoard"])
        XCTAssertEqual(subdir.route, .hotd0g)

        for (root, leaf, expectedDirectory) in [
            ("/private/var/mobile/Containers/Data/Application",
             "/private/var/mobile/Containers/Data/Application/ABC/Documents",
             ["ABC", "Documents"]),
            ("/private/var/mobile/Containers/Shared/AppGroup",
             "/private/var/mobile/Containers/Shared/AppGroup/ABC",
             ["ABC"])
        ] {
            let mapped = try PrivilegedDirectoryAccess.request(
                access: .privateDirectory(rootPath: root),
                path: leaf,
                route: .auto
            )
            guard case .privateDirectory(let granted) = mapped.target else {
                return XCTFail("expected privateDirectory target for \(leaf)")
            }
            XCTAssertEqual(granted, root)
            XCTAssertEqual(mapped.directory, expectedDirectory)
        }

        // Structural roots are never granted themselves (no scope on
        // device); a deep path grants the first container below the
        // root and walks the remainder inside that grant.
        for (root, leaf, expectedGrant, expectedDirectory) in [
            ("/private/var/containers/Shared/SystemGroup",
             "/private/var/containers/Shared/SystemGroup/systemgroup.example",
             "/private/var/containers/Shared/SystemGroup/systemgroup.example",
             [String]()),
            ("/private/var/containers/Shared/SystemGroup",
             "/private/var/containers/Shared/SystemGroup/systemgroup.example/Library",
             "/private/var/containers/Shared/SystemGroup/systemgroup.example",
             ["Library"]),
            ("/private/var/containers/Bundle/Application",
             "/private/var/containers/Bundle/Application/ABC",
             "/private/var/containers/Bundle/Application/ABC",
             [String]()),
            ("/private/var/containers/Bundle/Application",
             "/private/var/containers/Bundle/Application/ABC/App.app",
             "/private/var/containers/Bundle/Application/ABC",
             ["App.app"])
        ] {
            let mapped = try PrivilegedDirectoryAccess.request(
                access: .privateDirectory(rootPath: root),
                path: leaf,
                route: .auto
            )
            guard case .privateDirectory(let granted) = mapped.target else {
                return XCTFail("expected privateDirectory target for \(leaf)")
            }
            XCTAssertEqual(granted, expectedGrant)
            XCTAssertEqual(mapped.directory, expectedDirectory)
        }

        // The exact structural root itself must refuse, never acquire.
        for root in ["/private/var/containers/Shared/SystemGroup",
                     "/private/var/containers/Bundle/Application"] {
            XCTAssertThrowsError(try PrivilegedDirectoryAccess.request(
                access: .privateDirectory(rootPath: root),
                path: root,
                route: .auto
            ))
        }

        let passes = FileLocationAccess.passes(
            rootPath: "/private/var/mobile/Library/Passes/Cards"
        )
        let cards = try PrivilegedDirectoryAccess.request(
            access: passes,
            path: "/private/var/mobile/Library/Passes/Cards",
            route: .auto
        )
        guard case .passes = cards.target else {
            return XCTFail("expected leaf passes target at the cards root")
        }
        XCTAssertEqual(cards.directory, [])

        let passSubdir = try PrivilegedDirectoryAccess.request(
            access: passes,
            path: "/private/var/mobile/Library/Passes/Cards/pass-1",
            route: .auto
        )
        guard case .passes = passSubdir.target else {
            return XCTFail("expected leaf passes target for a pass subdirectory")
        }
        XCTAssertEqual(passSubdir.directory, ["pass-1"])

        let group = FileLocationAccess.appGroup(
            identifier: "group.atp01.osmium",
            rootPath: "/private/var/mobile/Containers/Shared/AppGroup/ABC"
        )
        let grouped = try PrivilegedDirectoryAccess.request(
            access: group,
            path: "/private/var/mobile/Containers/Shared/AppGroup/ABC/Inbox",
            route: .hotd0g
        )
        guard case .appGroup(let identifier) = grouped.target else {
            return XCTFail("expected appGroup target")
        }
        XCTAssertEqual(identifier, "group.atp01.osmium")
        XCTAssertEqual(grouped.directory, ["Inbox"])
        // A sandbox-served container is never asked of a system route.
        XCTAssertEqual(grouped.route, .auto)
    }

    func testContainmentRejectsEscapesAndMalformedPaths() {
        let library = FileLocationAccess.privateDirectory(
            rootPath: "/private/var/mobile/Library"
        )
        for path in [
            "/private/var/mobile",
            "/private/var/mobile/Library/../Preferences",
            "/private/var/mobile/Library//SpringBoard",
            "/private/var/mobile/Library/./SpringBoard",
            "relative/path"
        ] {
            XCTAssertThrowsError(
                try PrivilegedDirectoryAccess.request(
                    access: library,
                    path: path,
                    route: .auto
                ),
                "accepted \(path)"
            )
        }
    }

    func testNewItemNameValidation() throws {
        XCTAssertEqual(
            try PrivilegedDirectoryAccess.validateNewItemName("  notes.txt "),
            "notes.txt"
        )
        for name in ["", " ", ".", "..", "a/b", "a\\b", ".osmium-stage-x"] {
            XCTAssertThrowsError(
                try PrivilegedDirectoryAccess.validateNewItemName(name),
                "accepted \(name.debugDescription)"
            )
        }
    }

    @MainActor
    func testProbeReportsRealAvailabilityAndFailure() async throws {
        let root = try makeTemporaryDirectory()
        try Data("x".utf8).write(to: root.appendingPathComponent("seed.txt"))

        let availableModel = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: FileLocationsAccessSpy(root: root)
        )
        await availableModel.probeAll()
        XCTAssertFalse(availableModel.allPrivilegedUnavailable)
        let library = try XCTUnwrap(
            availableModel.locations.first { $0.id == "mobile-library" }
        )
        guard case .available(_, let writeState, let entryCount) =
                availableModel.probes[library.id] ?? .notProbed
        else {
            return XCTFail("expected available probe")
        }
        // Privileged directories are never probe-written;
        // the green badge is the assumed-writable display
        // policy, not a probe write.
        XCTAssertEqual(writeState, .assumedWritable)
        XCTAssertEqual(entryCount, 1)

        // The mismatched-certificate state: every privileged acquisition
        // fails, and the model must say so instead of claiming access.
        let deniedModel = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: FileLocationsAccessSpy(root: root, failure: .permissionDenied)
        )
        XCTAssertFalse(deniedModel.allPrivilegedUnavailable)
        await deniedModel.probeAll()
        XCTAssertTrue(deniedModel.allPrivilegedUnavailable)
        guard case .unavailable(let message) =
                deniedModel.probes[library.id] ?? .notProbed
        else {
            return XCTFail("expected unavailable probe")
        }
        XCTAssertEqual(message, SystemAccessError.permissionDenied.localizedDescription)
        // Documents stays available: the sandbox is not the privileged route.
        guard case .available = deniedModel.probes["documents"] ?? .notProbed else {
            return XCTFail("expected Documents to remain available")
        }
    }

    @MainActor
    func testPrivilegedDirectoryListsAndCreatesThroughLease() async throws {
        let root = try makeTemporaryDirectory()
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Existing", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("hello".utf8).write(to: root.appendingPathComponent("a.txt"))

        let model = PrivilegedDirectoryModel(
            locationAccess: .privateDirectory(rootPath: "/private/var/mobile/Library"),
            path: "/private/var/mobile/Library",
            allowsAssumedWritable: true,
            access: FileLocationsAccessSpy(root: root)
        )
        await model.load()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.entries.map(\.name), ["Existing", "a.txt"])
        XCTAssertEqual(
            model.entries.last?.absolutePath,
            "/private/var/mobile/Library/a.txt"
        )
        XCTAssertEqual(model.writeState, .assumedWritable)

        let folderError = await model.createFolder(named: "Created")
        XCTAssertNil(folderError)
        // Write + readback earns verified.
        XCTAssertEqual(model.writeState, .verified)
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: root.appendingPathComponent("Created").path
            )
        )

        let fileError = await model.createTextFile(named: "new.txt", content: "body")
        XCTAssertNil(fileError)
        XCTAssertEqual(
            try String(
                contentsOf: root.appendingPathComponent("new.txt"),
                encoding: .utf8
            ),
            "body"
        )

        // Existing names are refused, never silently overwritten.
        let duplicateError = await model.createTextFile(named: "a.txt", content: "clobber")
        XCTAssertNotNil(duplicateError)
        XCTAssertEqual(
            try String(
                contentsOf: root.appendingPathComponent("a.txt"),
                encoding: .utf8
            ),
            "hello"
        )
        let duplicateFolderError = await model.createFolder(named: "Existing")
        XCTAssertNotNil(duplicateFolderError)
    }

    @MainActor
    func testPrivilegedAccessModelReportsGrantedAndNotGranted() async throws {
        let root = try makeTemporaryDirectory()
        try "[hotd0g] probe line\n".write(
            to: root.appendingPathComponent("osmium-system-access.log"),
            atomically: true,
            encoding: .utf8
        )

        let granted = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(root: root),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await granted.check()
        guard case .granted = granted.state else {
            return XCTFail("expected granted, got \(granted.state)")
        }

        let denied = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(root: root, failure: .permissionDenied),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await denied.check()
        guard case .notGranted(let message) = denied.state else {
            return XCTFail("expected notGranted, got \(denied.state)")
        }
        XCTAssertEqual(message, SystemAccessError.permissionDenied.localizedDescription)
        XCTAssertEqual(denied.lastLogLine, "[hotd0g] probe line")

        // Mixed results are partial, not a binary not-granted verdict.
        let partial = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(root: root, failingTargetNames: ["passes"]),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await partial.check()
        guard case .partial(let grantedAreas, let reachableAreas, let deniedAreas, let unverifiedAreas, _) = partial.state else {
            return XCTFail("expected partial, got \(partial.state)")
        }
        XCTAssertTrue(grantedAreas.contains(PrivilegedProbeArea.springBoard.displayName))
        XCTAssertEqual(reachableAreas, [])
        XCTAssertEqual(deniedAreas, [PrivilegedProbeArea.walletPasses.displayName])
        XCTAssertEqual(unverifiedAreas, [])
    }

    @MainActor
    func testPrivilegedAccessModelCancelledSubProbeIsUnverifiedNotFailure() async throws {
        let root = try makeTemporaryDirectory()
        // Device shape 2026-12-25: some areas granted, one denied, one
        // sub-probe cancelled. The cancelled area must not flip the
        // granted ones or surface as the overall error.
        let model = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root,
                failingTargetNames: ["passes"],
                cancellingTargetNames: ["Preferences"]
            ),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await model.check()
        guard case .partial(let grantedAreas, let reachableAreas, let deniedAreas, let unverifiedAreas, _) = model.state else {
            return XCTFail("expected partial, got \(model.state)")
        }
        XCTAssertTrue(grantedAreas.contains(PrivilegedProbeArea.springBoard.displayName))
        XCTAssertTrue(grantedAreas.contains(PrivilegedProbeArea.appGroups.displayName))
        XCTAssertEqual(reachableAreas, [])
        XCTAssertEqual(deniedAreas, [PrivilegedProbeArea.walletPasses.displayName])
        XCTAssertEqual(unverifiedAreas,
                       [PrivilegedProbeArea.preferences.displayName])
    }

    @MainActor
    func testPrivilegedAccessModelAllCancelledIsUnverifiedNotNotGranted() async throws {
        let root = try makeTemporaryDirectory()
        let model = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root,
                cancellingTargetNames: ["privateDirectory", "systemGroup", "passes"]
            ),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await model.check()
        guard case .unverified(
            let deniedAreas, let unverifiedAreas,
            let previouslyVerifiedAreas, _
        ) = model.state else {
            return XCTFail("expected unverified, got \(model.state)")
        }
        XCTAssertEqual(deniedAreas, [])
        XCTAssertEqual(unverifiedAreas.count, 5)
        XCTAssertEqual(previouslyVerifiedAreas, [])
    }

    @MainActor
    func testPrivilegedAccessModelCallerCancellationDoesNotLatchFailure() async throws {
        let root = try makeTemporaryDirectory()
        // The banner's SwiftUI task is cancelled when the view
        // disappears mid-probe; the probe itself must still reach a
        // real verdict instead of latching CancellationError.
        let model = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(root: root, delay: .milliseconds(150)),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        let task = Task { await model.check() }
        task.cancel()
        await task.value
        guard case .granted = model.state else {
            return XCTFail("expected granted despite caller cancellation, got \(model.state)")
        }
    }

    @MainActor
    func testPrivilegedAccessAggregateCombinations() {
        // All granted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: ["Library"], denied: [], unverified: [],
                routeName: "hotd0g", firstFailure: ""),
            .granted(routeName: "hotd0g"))
        // Some granted: partial, never the reinstall verdict.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: ["Library"], denied: [PrivilegedProbeArea.walletPasses.displayName], unverified: ["MobileGestalt"],
                routeName: "hotd0g", firstFailure: "denied"),
            .partial(grantedAreas: ["Library"], reachableAreas: [],
                     deniedAreas: [PrivilegedProbeArea.walletPasses.displayName],
                     unverifiedAreas: ["MobileGestalt"],
                     previouslyVerifiedAreas: []))
        // None granted but verdict incomplete: unverified, not notGranted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], denied: ["Library"], unverified: ["MobileGestalt"],
                routeName: "hotd0g", firstFailure: "denied"),
            .unverified(deniedAreas: ["Library"], unverifiedAreas: ["MobileGestalt"],
                        previouslyVerifiedAreas: [], message: "denied"))
        // Every area really denied: only then notGranted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], denied: ["Library", PrivilegedProbeArea.appGroups.displayName], unverified: [],
                routeName: "hotd0g", firstFailure: "denied"),
            .notGranted(message: "denied"))
        // No evidence at all is never all-green.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], denied: [], unverified: [],
                routeName: "hotd0g", firstFailure: "denied"),
            .notGranted(message: "denied"))
        // Med5: previously verified (not rechecked this round)
        // blocks all-green even when everything else granted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: ["Library"], denied: [], unverified: [],
                previouslyVerified: [PrivilegedProbeArea.walletPasses.displayName],
                routeName: "hotd0g", firstFailure: "did not answer"),
            .partial(grantedAreas: ["Library"], reachableAreas: [],
                     deniedAreas: [], unverifiedAreas: [],
                     previouslyVerifiedAreas: [
                        PrivilegedProbeArea.walletPasses.displayName]))
        // Previously verified alone is no fresh verdict: it
        // neither resurrects partial nor reads notGranted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], denied: ["Library"], unverified: [],
                previouslyVerified: [PrivilegedProbeArea.walletPasses.displayName],
                routeName: "hotd0g", firstFailure: "did not answer"),
            .unverified(deniedAreas: ["Library"], unverifiedAreas: [],
                        previouslyVerifiedAreas: [
                            PrivilegedProbeArea.walletPasses.displayName],
                        message: "did not answer"))
    }
    @MainActor
    func testGrantedButNotListableIsReachableNotDenied() async throws {
        let root = try makeTemporaryDirectory()
        // Grant landed but listing refused reads reachable, never
        // denied. (Banner probes exploit-scope areas only since
        // 0.3.4: Library root / MobileGestalt no longer gate it.)
        let model = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root,
                listFailingTargetNames: ["SpringBoard"]
            ),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await model.check()
        guard case .partial(
            let grantedAreas, let reachableAreas,
            let deniedAreas, let unverifiedAreas, _
        ) = model.state else {
            return XCTFail("expected partial, got \(model.state)")
        }
        XCTAssertTrue(reachableAreas.contains(PrivilegedProbeArea.springBoard.displayName), "\(reachableAreas)")
        XCTAssertEqual(deniedAreas, [])
        XCTAssertEqual(unverifiedAreas, [])
        XCTAssertFalse(grantedAreas.contains(PrivilegedProbeArea.springBoard.displayName))

        // Aggregate: reachable alone is partial, never notGranted and
        // never all-green granted.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], reachable: ["Library"], denied: [],
                unverified: [], routeName: "hotd0g", firstFailure: "x"),
            .partial(grantedAreas: [], reachableAreas: ["Library"],
                     deniedAreas: [], unverifiedAreas: [],
                     previouslyVerifiedAreas: []))
        // Reachable mixed with denied/unverified stays partial and
        // keeps every bucket distinct.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [PrivilegedProbeArea.appGroups.displayName], reachable: ["Library"],
                denied: [PrivilegedProbeArea.walletPasses.displayName], unverified: ["MobileGestalt"],
                routeName: "hotd0g", firstFailure: "x"),
            .partial(grantedAreas: [PrivilegedProbeArea.appGroups.displayName],
                     reachableAreas: ["Library"],
                     deniedAreas: [PrivilegedProbeArea.walletPasses.displayName],
                     unverifiedAreas: ["MobileGestalt"],
                     previouslyVerifiedAreas: []))

        // Files locations probe: same conflation, same fix.
        let locations = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: FileLocationsAccessSpy(
                root: root, listFailingTargetNames: ["Library"])
        )
        let library = try XCTUnwrap(
            locations.locations.first { $0.id == "mobile-library" })
        let probe = await locations.probe(library)
        guard case .partial = probe else {
            return XCTFail("expected partial probe, got \(probe)")
        }
    }

    @MainActor
    func testListTransientFailureIsUnverifiedNotReachable() async throws {
        let root = try makeTemporaryDirectory()
        // A non-permission list failure (timeout, missing-entry
        // race...) is no verdict: it must not pin reachable/partial
        // for the full cache TTL.
        for listError in [SystemAccessError.timedOut, .missing] {
            let model = PrivilegedAccessModel(
                access: FileLocationsAccessSpy(
                    root: root,
                    listFailingTargetNames: ["SpringBoard"],
                    listFailureError: listError
                ),
                documentsRootURL: root,
                evidenceDefaults: isolatedEvidenceDefaults())
            await model.check()
            if listError == .timedOut {
                // Med2/Grok R2: a transient list failure is
                // the same not-answering daemon, so the
                // round stops — remaining areas are
                // unverified unprobed and, with nothing
                // granted yet, the banner is unverified,
                // never partial/reachable.
                guard case .unverified(
                    let deniedAreas, let unverifiedAreas, _, _
                ) = model.state else {
                    return XCTFail(
                        "expected unverified, got \(model.state)")
                }
                XCTAssertEqual(deniedAreas, [])
                XCTAssertEqual(unverifiedAreas.count, 5)
                XCTAssertTrue(unverifiedAreas.contains(
                    PrivilegedProbeArea.springBoard.displayName))
            } else {
                // Non-transient no-verdict: round continues,
                // other areas grant, SpringBoard alone is
                // unverified inside a partial banner.
                guard case .partial(
                    _, let reachableAreas, let deniedAreas,
                    let unverifiedAreas, _
                ) = model.state else {
                    return XCTFail(
                        "expected partial, got \(model.state)")
                }
                XCTAssertEqual(reachableAreas, [], "\(listError)")
                XCTAssertEqual(deniedAreas, [], "\(listError)")
                XCTAssertEqual(
                    unverifiedAreas,
                    [PrivilegedProbeArea.springBoard.displayName],
                    "\(listError)")
            }
        }
    }

    @MainActor
    func testProbeCacheTTLTransientVsReachable() async throws {
        let root = try makeTemporaryDirectory()
        // Transient list failure: verdict caches 60s only, so a
        // loaded daemon cannot pin an unverified banner for 300s.
        let transient = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root,
                listFailingTargetNames: ["SpringBoard"],
                listFailureError: .timedOut
            ),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await transient.check()
        // SpringBoard is probed first; its transient list
        // failure stops the round (Med2), so every area is
        // unverified and the 60s expiry can only come from
        // the transient TTL.
        guard case .unverified(
            let deniedAreas, let unverifiedAreas,
            let previouslyVerifiedAreas, _
        ) = transient.state else {
            return XCTFail("expected unverified, got \(transient.state)")
        }
        XCTAssertEqual(unverifiedAreas.count, 5)
        XCTAssertEqual(previouslyVerifiedAreas, [])
        XCTAssertEqual(deniedAreas, [])
        XCTAssertNotNil(transient.probeCache.bannerState(
            now: Date().addingTimeInterval(30)))
        XCTAssertNil(transient.probeCache.bannerState(
            now: Date().addingTimeInterval(61)))

        // Permission refusal is structural evidence: reachable
        // caches the full 300s.
        let reachable = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root,
                listFailingTargetNames: ["SpringBoard"]
            ),
            documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await reachable.check()
        XCTAssertNotNil(reachable.probeCache.bannerState(
            now: Date().addingTimeInterval(61)))
        XCTAssertNil(reachable.probeCache.bannerState(
            now: Date().addingTimeInterval(301)))
    }

    @MainActor
    func testLocationsFallbackFromUnverifiedCachesBriefly() async throws {
        let root = try makeTemporaryDirectory()
        // Library list times out (unverified) while children work:
        // fallback shows partial, but transient evidence must not
        // pin the locations cache for the full TTL.
        let locations = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: FileLocationsAccessSpy(
                root: root,
                listFailingTargetNames: ["Library"],
                listFailureError: .timedOut,
                // Root only: SpringBoard/Preferences acquire at the
                // Library ancestor with a subdirectory, so without
                // this they list-fail too and their unverified
                // verdicts would mask the fallback TTL branch.
                listFailureRootOnly: true
            )
        )
        await locations.probeAll()
        guard case .partial = locations.probes["mobile-library"]
            ?? .notProbed else {
            return XCTFail(
                "expected fallback partial, got "
                    + "\(String(describing: locations.probes["mobile-library"]))")
        }
        // Isolation proof: children really worked, so the brief
        // TTL can only come from fallback-from-unverified.
        for child in ["springboard", "preferences"] {
            guard case .available = locations.probes[child]
                ?? .notProbed else {
                return XCTFail(
                    "expected \(child) available, got "
                        + "\(String(describing: locations.probes[child]))")
            }
        }
        XCTAssertNotNil(locations.probeCache.locationProbes(
            now: Date().addingTimeInterval(30)))
        XCTAssertNil(locations.probeCache.locationProbes(
            now: Date().addingTimeInterval(61)))
    }

    @MainActor
    func testListPermissionRefusalTable() {
        // Only permission refusals prove reachable-not-listable.
        XCTAssertTrue(PrivilegedAccessModel.isListPermissionRefusal(
            SystemAccessError.permissionDenied))
        XCTAssertTrue(PrivilegedAccessModel.isListPermissionRefusal(
            SystemAccessError.posix(1)))   // EPERM
        XCTAssertTrue(PrivilegedAccessModel.isListPermissionRefusal(
            SystemAccessError.posix(13)))  // EACCES
        for error in [SystemAccessError.timedOut, .missing, .expired,
                      .closed, .invalidPath, .posix(24)] {  // EMFILE
            XCTAssertFalse(
                PrivilegedAccessModel.isListPermissionRefusal(error),
                "\(error)")
        }
        XCTAssertFalse(PrivilegedAccessModel.isListPermissionRefusal(
            CancellationError()))
        // No fresh granted/reachable: unverified, never a partial
        // with no granted/reachable line to back it.
        XCTAssertEqual(
            PrivilegedAccessModel.aggregate(
                granted: [], denied: [], unverified: ["Library"],
                routeName: "hotd0g", firstFailure: "x"),
            .unverified(deniedAreas: [], unverifiedAreas: ["Library"],
                        previouslyVerifiedAreas: [], message: "x"))
    }

    @MainActor
    func testProbeListTransientFailureIsUnverified() async throws {
        let root = try makeTemporaryDirectory()
        let locations = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: FileLocationsAccessSpy(
                root: root, listFailingTargetNames: ["Library"],
                listFailureError: .missing)
        )
        let library = try XCTUnwrap(
            locations.locations.first { $0.id == "mobile-library" })
        let probe = await locations.probe(library)
        guard case .unverified = probe else {
            return XCTFail("expected unverified probe, got \(probe)")
        }
    }

    @MainActor
    func testProbeCacheSkipsReprobeUntilForcedOrExpired() async throws {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(root: root)
        let model = PrivilegedAccessModel(access: spy, documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await model.check()
        let firstCount = await spy.acquisitionCount()
        XCTAssertGreaterThan(firstCount, 0)
        // Cached: appearing again must not re-probe.
        await model.check()
        let cachedCount = await spy.acquisitionCount()
        XCTAssertEqual(cachedCount, firstCount)
        // Manual re-probe forces.
        await model.check(force: true)
        let forcedCount = await spy.acquisitionCount()
        XCTAssertGreaterThan(forcedCount, firstCount)
        // Expired entry is ignored.
        let cache = PrivilegedProbeCache()
        cache.storeBanner(.granted(routeName: "hotd0g"),
                          at: Date().addingTimeInterval(-PrivilegedProbeCache.ttl - 1))
        XCTAssertNil(cache.bannerState())
        cache.storeBanner(.granted(routeName: "hotd0g"))
        XCTAssertNotNil(cache.bannerState())
    }

    @MainActor
    func testTransientFailureIsUnverifiedNotNotGranted() async throws {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(root: root)
        let model = PrivilegedAccessModel(access: spy, documentsRootURL: root,
            evidenceDefaults: isolatedEvidenceDefaults())
        await model.check()
        guard case .granted = model.state else {
            return XCTFail("expected granted first, got \(model.state)")
        }
        // Daemon now answers code -2 for everything: banner must
        // become unverified, never notGranted and never fake-green.
        await spy.setFailureOverride(
            .acquisitionFailed(route: .hotd0g, code: -2, reason: "did not answer"))
        let countBefore = await spy.acquisitionCount()
        await model.check(force: true)
        guard case .unverified = model.state else {
            return XCTFail("transient failure flipped banner to \(model.state)")
        }
        // Med2: the first -2 stops the round; the remaining
        // areas are unverified without hammering the daemon.
        let countAfter = await spy.acquisitionCount()
        XCTAssertEqual(countAfter - countBefore, 1)
    }

    /// Med2: a transient acquisition failure stops the banner
    /// round (remaining areas unverified, unprobed); a hard
    /// refusal does not — later areas still get their verdict.
    @MainActor
    func testBannerTransientStopsRoundHardRefusalContinues() async throws {
        let root = try makeTemporaryDirectory()
        let suite = "osmium.tests.banner-stop.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock {
            UserDefaults(suiteName: suite)?
                .removePersistentDomain(forName: suite)
        }

        // SpringBoard is probed first and answers -2.
        let transientSpy = FileLocationsAccessSpy(
            root: root, transientTargetNames: ["SpringBoard"])
        let transient = PrivilegedAccessModel(
            access: transientSpy, documentsRootURL: root,
            evidenceDefaults: defaults)
        await transient.check()
        guard case .unverified(
            let deniedAreas, let unverifiedAreas,
            let previouslyVerifiedAreas, _
        ) = transient.state else {
            return XCTFail("expected unverified, got \(transient.state)")
        }
        XCTAssertEqual(deniedAreas, [])
        XCTAssertEqual(previouslyVerifiedAreas, [])
        XCTAssertEqual(unverifiedAreas.count, 5)
        let transientCount = await transientSpy.acquisitionCount()
        XCTAssertEqual(
            transientCount, 1,
            "no probe after transient failure")

        // Same area hard-refused (EPERM shape): the round
        // continues and later areas are really probed.
        let deniedSpy = FileLocationsAccessSpy(
            root: root, failingTargetNames: ["SpringBoard"])
        let denied = PrivilegedAccessModel(
            access: deniedSpy, documentsRootURL: root,
            evidenceDefaults: defaults)
        await denied.check()
        guard case .partial(
            let grantedAreas, _, let deniedOnly, let unverifiedOnly, _
        ) = denied.state else {
            return XCTFail("expected partial, got \(denied.state)")
        }
        XCTAssertEqual(
            deniedOnly, [PrivilegedProbeArea.springBoard.displayName])
        XCTAssertEqual(unverifiedOnly, [])
        XCTAssertTrue(grantedAreas.contains(
            PrivilegedProbeArea.appData.displayName))
        let deniedCount = await deniedSpy.acquisitionCount()
        XCTAssertGreaterThan(deniedCount, 1)
    }

    @MainActor
    func testLocationsProbeCacheAndStructuralRoots() async throws {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(root: root)
        let model = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: spy
        )
        await model.probeAll()
        // Narrow System Group containers are probed individually;
        // the refused SystemGroup/Bundle roots never are, and the
        // installed-apps CSStore scan runs on open only.
        XCTAssertNotNil(model.probes["mobilegestalt-container"])
        // 0.3.8: profiles probe on open only, never automatic.
        XCTAssertEqual(model.probes["configuration-profiles-container"],
                       .notProbed)
        XCTAssertTrue(FileLocationsModel.onDemandProbeIDs
            .contains("configuration-profiles-container"))
        XCTAssertEqual(model.probes["installed-apps"], .notProbed)
        let acquisitions = await spy.acquisitions
        XCTAssertFalse(acquisitions.contains {
            $0.contains("Shared/SystemGroup\"") || $0.contains("Bundle/Application\"")
                || $0.contains("configurationprofiles")
        }, "structural roots/profiles must not be probed: \(acquisitions)")
        let firstCount = await spy.acquisitionCount()
        await model.probeAll()
        let cachedCount = await spy.acquisitionCount()
        XCTAssertEqual(cachedCount, firstCount, "cached probeAll must not re-acquire")
        await model.probeAll(force: true)
        let forcedCount = await spy.acquisitionCount()
        XCTAssertGreaterThan(forcedCount, firstCount)
    }

    /// Gemini R2 P3-1: cache replay preserves a manual
    /// on-demand verdict over the cached .notProbed.
    func testMergeCachedProbesPreservesOnDemandVerdict() {
        let cached: [String: FileLocationProbe] = [
            "configuration-profiles-container": .notProbed,
            "installed-apps": .notProbed,
            "springboard": .unavailable(message: "cached")
        ]
        let current: [String: FileLocationProbe] = [
            "configuration-profiles-container":
                .unavailable(message: "manual"),
            "springboard": .partial(message: "stale")
        ]
        let merged = FileLocationsModel.mergeCachedProbes(
            cached, preserving: current)
        XCTAssertEqual(
            merged["configuration-profiles-container"],
            .unavailable(message: "manual"))
        XCTAssertEqual(merged["installed-apps"], .notProbed)
        XCTAssertEqual(
            merged["springboard"], .unavailable(message: "cached"))
    }

    /// Stage 4: banner/locations rounds on one cache serialize
    /// through the probe-turn chain (never interleave acquires),
    /// and a later claim after the chain drains still runs.
    @MainActor
    func testProbeTurnChainSerializesRounds() async {
        let cache = PrivilegedProbeCache()
        // Reference box: a captured var in @MainActor escaping
        // closures is a Swift 6 concurrent-capture error.
        final class Events { var list: [String] = [] }
        let eventsBox = Events()
        var events: [String] { eventsBox.list }
        let first = cache.claimBannerTask {
            eventsBox.list.append("banner-start")
            try? await Task.sleep(for: .milliseconds(50))
            eventsBox.list.append("banner-end")
        }
        let second = cache.claimLocationsTask {
            eventsBox.list.append("locations-start")
            eventsBox.list.append("locations-end")
        }
        XCTAssertTrue(first.claimed)
        XCTAssertTrue(second.claimed)
        await first.task.value
        await second.task.value
        XCTAssertEqual(
            events,
            ["banner-start", "banner-end", "locations-start", "locations-end"])
        cache.clearBannerTask(id: first.id)
        cache.clearLocationsTask(id: second.id)
        // Chain drained: a fresh claim runs (tail was released).
        let third = cache.claimBannerTask { eventsBox.list.append("again") }
        await third.task.value
        XCTAssertEqual(events.last, "again")
    }

    /// Gate stage 13: the locations round stops acquiring after
    /// an acquire-stage transient failure (-2), exactly like the
    /// banner/app-root rounds. Remaining daemon-backed locations
    /// are unverified unprobed; Documents (sandbox) still probes.
    @MainActor
    func testLocationsTransientStopsRound() async throws {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(
            root: root, transientTargetNames: ["mobile/Library"])
        let model = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: spy
        )
        await model.probeAll()
        let acquisitions = await spy.acquisitions
        // The own App Group row (when the simulator resolves it)
        // is sandbox-served and may still probe; every
        // daemon-backed acquisition after the first is hammering.
        let daemonAcquisitions = acquisitions.filter {
            !$0.contains("appGroup")
        }
        XCTAssertEqual(
            daemonAcquisitions.count, 1,
            "no acquisition after transient failure: \(acquisitions)")
        for id in ["mobile-library", "springboard", "preferences",
                   "app-data-containers", "app-group-containers",
                   "mobilegestalt-container", "passes-cards"] {
            guard case .unverified = model.probes[id] ?? .notProbed
            else {
                return XCTFail(
                    "expected \(id) unverified, got "
                        + "\(String(describing: model.probes[id]))")
            }
        }
        guard case .available = model.probes["documents"]
            ?? .notProbed else {
            return XCTFail("Documents must still probe")
        }
        XCTAssertFalse(model.allPrivilegedUnavailable)
        // Not-rechecked verdict caches briefly, never full TTL.
        XCTAssertNotNil(model.probeCache.locationProbes(
            now: Date().addingTimeInterval(30)))
        XCTAssertNil(model.probeCache.locationProbes(
            now: Date().addingTimeInterval(61)))
    }

    /// Gate stage 14: list-stage descriptor exhaustion stops
    /// the locations round too. The Library grant landed but
    /// listing hit EMFILE; remaining distinct roots need
    /// descriptors (and daemon asks), so they are unverified
    /// unprobed — the banner/app-root discipline. Other
    /// list-stage failures still continue (sibling cache).
    @MainActor
    func testLocationsListDescriptorExhaustionStopsRound() async throws {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(
            root: root,
            listFailingTargetNames: ["mobile/Library"],
            listFailureError: .posix(24),  // EMFILE
            listFailureRootOnly: true)
        let model = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: spy
        )
        await model.probeAll()
        let acquisitions = await spy.acquisitions
        let daemonAcquisitions = acquisitions.filter {
            !$0.contains("appGroup")
        }
        XCTAssertEqual(
            daemonAcquisitions.count, 1,
            "no acquisition after list EMFILE: \(acquisitions)")
        for id in ["mobile-library", "springboard", "preferences",
                   "app-data-containers", "app-group-containers",
                   "mobilegestalt-container", "passes-cards"] {
            guard case .unverified = model.probes[id] ?? .notProbed
            else {
                return XCTFail(
                    "expected \(id) unverified, got "
                        + "\(String(describing: model.probes[id]))")
            }
        }
        guard case .available = model.probes["documents"]
            ?? .notProbed else {
            return XCTFail("Documents must still probe")
        }
        XCTAssertFalse(model.allPrivilegedUnavailable)
    }

    /// Gate stage 19: System Group extras probe last, so a
    /// MobileGestalt transient race cannot transient-stop the
    /// round before Wallet Passes (a core area) is probed.
    @MainActor
    func testLocationsSystemGroupTransientDoesNotBlockWallet()
        async throws
    {
        let root = try makeTemporaryDirectory()
        let spy = FileLocationsAccessSpy(
            root: root,
            transientTargetNames: ["mobilegestaltcache"])
        let model = FileLocationsModel(
            documentsRootURL: root,
            appGroupIdentifier: "group.atp01.osmium",
            access: spy
        )
        await model.probeAll()
        guard case .available = model.probes["passes-cards"]
            ?? .notProbed else {
            return XCTFail(
                "Wallet must probe before System Group extras, got "
                    + "\(String(describing: model.probes["passes-cards"]))")
        }
        guard case .unverified = model.probes["mobilegestalt-container"]
            ?? .notProbed else {
            return XCTFail("MobileGestalt transient stays unverified")
        }
    }

    func testIsTransientCodes() {
        XCTAssertTrue(PrivilegedAccessModel.isTransient(SystemAccessError.timedOut))
        for code in [-2, -6, -10, -44] {
            XCTAssertTrue(PrivilegedAccessModel.isTransient(
                SystemAccessError.acquisitionFailed(route: .hotd0g, code: code, reason: "x")))
        }
        // Descriptor exhaustion is a no-verdict transient too:
        // it must stop the round, never read as a hard denial.
        for code: Int32 in [24, 23] {  // EMFILE, ENFILE
            XCTAssertTrue(PrivilegedAccessModel.isTransient(
                SystemAccessError.posix(code)))
        }
        XCTAssertFalse(PrivilegedAccessModel.isTransient(SystemAccessError.permissionDenied))
        XCTAssertFalse(PrivilegedAccessModel.isTransient(
            SystemAccessError.acquisitionFailed(route: .hotd0g, code: -5, reason: "x")))
    }
}

/// 0.3.3: Files merged into Home — four tabs, directory navigation
/// lands on the Home stack.
final class HomeFilesMergeRouterTests: XCTestCase {
    @MainActor
    func testFourTabsAndDirectoryNavigationUsesHomeStack() {
        XCTAssertEqual(AppTab.allCases, [.home, .personalization, .toolbox, .settings])
        let router = AppRouter()
        router.selectedTab = .settings
        router.navigateToDirectory("a/b")
        XCTAssertEqual(router.selectedTab, .home)
        XCTAssertEqual(router.homePath, [
            .fileDirectory(relativePath: ""),
            .fileDirectory(relativePath: "a"),
            .fileDirectory(relativePath: "a/b"),
        ])
        router.popToRoot(tab: .home)
        XCTAssertTrue(router.homePath.isEmpty)
        // Pop identity: only the route still on top pops.
        router.navigateToDirectory("a")
        router.pop(in: .home, ifTop: .fileDirectory(relativePath: "zzz"))
        XCTAssertEqual(router.homePath.count, 2)
        router.pop(in: .home, ifTop: .fileDirectory(relativePath: "a"))
        XCTAssertEqual(router.homePath, [.fileDirectory(relativePath: "")])
    }

    /// Stage 10: FileViewer close pops the real stack route;
    /// via .fileEditor a synthesized .fileViewer never matches.
    @MainActor
    func testFileEditorRoutePopsByRealRouteOnly() {
        let router = AppRouter()
        router.push(.fileEditor(relativePath: "a.txt"), in: .home)
        router.pop(in: .home, ifTop: .fileViewer(
            location: .documents(relativePath: "a.txt"), mode: .text))
        XCTAssertEqual(router.homePath, [.fileEditor(relativePath: "a.txt")])
        router.pop(in: .home, ifTop: .fileEditor(relativePath: "a.txt"))
        XCTAssertTrue(router.homePath.isEmpty)
    }

    /// Stage 13: dirty veto tokens refuse stack replacement with
    /// an explanation; one editor's token removal does not clear
    /// another's; duplicate-top push is ignored.
    @MainActor
    func testDirtyVetoTokensAndDuplicatePush() {
        let router = AppRouter()
        router.push(.fileEditor(relativePath: "a.txt"), in: .home)
        router.push(.fileEditor(relativePath: "a.txt"), in: .home)
        XCTAssertEqual(router.homePath.count, 1)
        let tokenA = UUID()
        let tokenB = UUID()
        router.dirtyEditorTokens[.home] = [tokenA, tokenB]
        router.popToRoot(tab: .home)
        XCTAssertEqual(router.homePath.count, 1)
        XCTAssertNotNil(router.navigationRefusal)
        router.dirtyEditorTokens[.home]?.remove(tokenA)
        router.navigateToDirectory("x")
        XCTAssertEqual(router.homePath, [.fileEditor(relativePath: "a.txt")])
        router.dirtyEditorTokens[.home]?.remove(tokenB)
        router.popToRoot(tab: .home)
        XCTAssertTrue(router.homePath.isEmpty)
    }

    /// Stage 15: page disappear (tab switch) must not clear the
    /// handle's dirty state — that dropped the veto and let
    /// another tab replace the stack under a live draft. Discard
    /// refreshes the handle synchronously via the state provider.
    @MainActor
    func testHandleUnregisterKeepsDirtyAndDiscardRefreshes() async {
        final class Box { var dirty = true }
        let box = Box()
        let handle = EditorPageHandle()
        handle.register(
            pageKey: "text",
            apply: {},
            discard: { box.dirty = false },
            state: { (isDirty: box.dirty, isApplying: false, canApply: box.dirty) }
        )
        handle.update(isDirty: true, isApplying: false, canApply: true)
        handle.unregister(pageKey: "text")
        XCTAssertTrue(handle.isDirty, "tab-switch disappear keeps dirty veto state")
        XCTAssertFalse(handle.canApply)

        handle.register(
            pageKey: "text",
            apply: {},
            discard: { box.dirty = false },
            state: { (isDirty: box.dirty, isApplying: false, canApply: box.dirty) }
        )
        handle.update(isDirty: true, isApplying: false, canApply: true)
        await handle.performDiscard()
        XCTAssertFalse(handle.isDirty, "discard refreshes handle without waiting for onChange")
    }

    /// Stage 15: reopening an already-open file pops to its
    /// existing editor instead of stacking a second draft.
    @MainActor
    func testOpenDocumentFilePopsToExistingEditor() {
        let router = AppRouter()
        let item = FileItem(
            name: "a.txt", relativePath: "a.txt",
            url: URL(fileURLWithPath: "/tmp/a.txt"),
            isDirectory: false, size: 1, modifiedAt: Date())
        router.openDocumentFile(item, in: .toolbox)
        XCTAssertEqual(router.selectedTab, .toolbox)
        XCTAssertEqual(router.toolboxPath.count, 1)
        router.push(.module(.cleaner), in: .toolbox)
        router.openDocumentFile(item, in: .toolbox)
        XCTAssertEqual(router.toolboxPath.count, 1, "pop-to-existing, no duplicate editor")
    }

    @MainActor
    func testInstalledAppsMappingOnlyVerifiedBundlePaths() {
        let snapshot = LaunchServicesSnapshot(
            storePath: nil, layoutLabel: "27.3",
            displayNames: ["com.example.alpha": "Alpha"],
            bundleNames: [:], containerToBundleID: [:],
            bundlePaths: [
                "com.example.alpha":
                    "/private/var/containers/Bundle/Application/11111111-1111-1111-1111-111111111111/Alpha.app",
                "com.example.dataonly":
                    "/private/var/mobile/Containers/Data/Application/22222222-2222-2222-2222-222222222222",
                "com.example.escape": "/private/var/mobile/Library/Evil.app"
            ],
            groupContainerToGroupID: [:], allContainerPaths: [])
        let apps = InstalledAppsModel.apps(from: snapshot)
        XCTAssertEqual(apps.map(\.bundleID), ["com.example.alpha"])
        XCTAssertEqual(apps.first?.displayName, "Alpha")
    }

    /// agy High3: /var spelling must hit structural/Wallet checks.
    func testRequestNormalizesVarSpellingFirst() throws {
        XCTAssertThrowsError(try PrivilegedDirectoryAccess.request(
            access: .privateDirectory(
                rootPath: "/var/containers/Bundle/Application"),
            path: "/var/containers/Bundle/Application",
            route: .auto))
        let wallet = try PrivilegedDirectoryAccess.request(
            access: .privateDirectory(rootPath: "/var/mobile/Library"),
            path: "/var/mobile/Library/Passes/Cards/ABC",
            route: .auto)
        XCTAssertEqual(wallet.directory, ["ABC"])
        if case .passes = wallet.target {} else {
            XCTFail("wallet descendant must use passes target")
        }
    }
}

final class WalletAccessEvidenceTests: XCTestCase {
    func testReadEvidenceDoesNotImplyWrite() throws {
        let suite = "osmium.tests.wallet-evidence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(WalletAccessEvidence.readVerified(defaults: defaults))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(defaults: defaults))
        WalletAccessEvidence.recordReadVerified(defaults: defaults)
        XCTAssertTrue(WalletAccessEvidence.readVerified(defaults: defaults))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(defaults: defaults))
        WalletAccessEvidence.recordWriteVerified(defaults: defaults)
        XCTAssertTrue(WalletAccessEvidence.writeVerified(defaults: defaults))
        XCTAssertTrue(WalletAccessEvidence.readVerified(defaults: defaults))
    }


    /// Gate stage 43: a future-dated evidence timestamp is
    /// not proof yet.
    func testFutureEvidenceNotVerified() {
        let future = Date().addingTimeInterval(3600)
        XCTAssertFalse(WalletAccessEvidence.isVerified(
            at: future.timeIntervalSince1970,
            boundEnvironment: WalletAccessEvidence
                .currentEnvironment))
    }

    @MainActor
    func testSandboxWriteProbeVerifiesAndCleansUp() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("osmium-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(
            at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertEqual(
            FileLocationsModel.probeSandboxWrite(in: root), .verified)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: root.path),
            [])
    }
}

final class PrivilegedWriteStateAndEvidenceTests: XCTestCase {
    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("PrivilegedWriteStateTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o755], ofItemAtPath: url.path)
            try? FileManager.default.removeItem(at: url)
        }
        return url
    }

    private func makeEvidenceDefaults() throws -> (UserDefaults, String) {
        let suite = "osmium.tests.wallet-evidence.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        // Capture only the suite name (Sendable): capturing the
        // nonisolated UserDefaults in the teardown closure is a
        // Swift 6 sending error.
        addTeardownBlock {
            UserDefaults(suiteName: suite)?
                .removePersistentDomain(forName: suite)
        }
        return (defaults, suite)
    }

    /// Evidence is bound to its environment, read/write bindings
    /// are separate, legacy unbound timestamps are not trusted,
    /// and clear() voids everything.
    func testEvidenceBindingAndClear() throws {
        let (defaults, _) = try makeEvidenceDefaults()
        // Legacy pre-binding timestamp: not trusted.
        defaults.set(Date().timeIntervalSince1970,
                     forKey: WalletAccessEvidence.readVerifiedAtKey)
        XCTAssertFalse(WalletAccessEvidence.readVerified(
            defaults: defaults, environment: "env-a"))

        WalletAccessEvidence.recordWriteVerified(
            defaults: defaults, environment: "env-a")
        XCTAssertTrue(WalletAccessEvidence.readVerified(
            defaults: defaults, environment: "env-a"))
        XCTAssertTrue(WalletAccessEvidence.writeVerified(
            defaults: defaults, environment: "env-a"))
        // OS/app update: neither verdict carries over.
        XCTAssertFalse(WalletAccessEvidence.readVerified(
            defaults: defaults, environment: "env-b"))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(
            defaults: defaults, environment: "env-b"))
        // Re-earning read in the new environment must not
        // resurrect the old write verdict.
        WalletAccessEvidence.recordReadVerified(
            defaults: defaults, environment: "env-b")
        XCTAssertTrue(WalletAccessEvidence.readVerified(
            defaults: defaults, environment: "env-b"))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(
            defaults: defaults, environment: "env-b"))

        WalletAccessEvidence.clear(defaults: defaults)
        XCTAssertFalse(WalletAccessEvidence.readVerified(
            defaults: defaults, environment: "env-b"))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(
            defaults: defaults, environment: "env-a"))
    }

    /// Hard Wallet denial clears seeded evidence and is never
    /// overridden by it; a transient failure keeps bound
    /// evidence as previously-verified history only (Med5):
    /// Cards was not listed this round, so the banner is
    /// partial, never all-green, and Wallet is neither granted
    /// nor "not verified yet". The -2 also stops the round
    /// (Med2): App Data, probed after Wallet, is unverified
    /// without an acquisition.
    @MainActor
    func testWalletEvidenceHardDenialClearsTransientPreviouslyVerified() async throws {
        let root = try makeTemporaryDirectory()
        try Data("seed".utf8).write(to: root.appendingPathComponent("seed.txt"))
        let wallet = PrivilegedProbeArea.walletPasses.displayName

        let (deniedDefaults, _) = try makeEvidenceDefaults()
        WalletAccessEvidence.recordWriteVerified(defaults: deniedDefaults)
        let denied = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root, failingTargetNames: ["passes"]),
            documentsRootURL: root,
            evidenceDefaults: deniedDefaults)
        await denied.check()
        guard case .partial(let granted, _, let deniedAreas, _, _) = denied.state
        else { return XCTFail("expected partial, got \(denied.state)") }
        XCTAssertEqual(deniedAreas, [wallet])
        XCTAssertFalse(granted.contains(wallet))
        XCTAssertFalse(WalletAccessEvidence.readVerified(defaults: deniedDefaults))
        XCTAssertFalse(WalletAccessEvidence.writeVerified(defaults: deniedDefaults))

        let (transientDefaults, _) = try makeEvidenceDefaults()
        WalletAccessEvidence.recordReadVerified(defaults: transientDefaults)
        let transientSpy = FileLocationsAccessSpy(
            root: root, transientTargetNames: ["passes"])
        let transient = PrivilegedAccessModel(
            access: transientSpy,
            documentsRootURL: root,
            evidenceDefaults: transientDefaults)
        await transient.check()
        guard case .partial(
            let grantedAreas, let reachableAreas, let deniedAreas,
            let unverifiedAreas, let previouslyVerifiedAreas
        ) = transient.state else {
            return XCTFail(
                "stale evidence must not make the banner all-green, "
                    + "got \(transient.state)")
        }
        XCTAssertEqual(previouslyVerifiedAreas, [wallet])
        XCTAssertFalse(grantedAreas.contains(wallet))
        XCTAssertFalse(unverifiedAreas.contains(wallet))
        XCTAssertEqual(reachableAreas, [])
        XCTAssertEqual(deniedAreas, [])
        // Med2: App Data comes after Wallet; the Wallet -2
        // stops the round, so it is unverified unprobed.
        XCTAssertEqual(
            unverifiedAreas,
            [PrivilegedProbeArea.appData.displayName])
        let acquisitions = await transientSpy.acquisitions
        XCTAssertFalse(
            acquisitions.contains { $0.contains("Data/Application") },
            "no acquisition after transient failure: \(acquisitions)")
        XCTAssertTrue(WalletAccessEvidence.readVerified(defaults: transientDefaults))
        // Not-rechecked verdict caches briefly, never full TTL.
        XCTAssertNotNil(transient.probeCache.bannerState(
            now: Date().addingTimeInterval(30)))
        XCTAssertNil(transient.probeCache.bannerState(
            now: Date().addingTimeInterval(61)))
    }

    /// Reachable Wallet (grant landed, listing refused) also
    /// voids past evidence.
    @MainActor
    func testWalletReachableClearsEvidence() async throws {
        let root = try makeTemporaryDirectory()
        try Data("seed".utf8).write(to: root.appendingPathComponent("seed.txt"))
        let (defaults, _) = try makeEvidenceDefaults()
        WalletAccessEvidence.recordReadVerified(defaults: defaults)
        let model = PrivilegedAccessModel(
            access: FileLocationsAccessSpy(
                root: root, listFailingTargetNames: ["passes"]),
            documentsRootURL: root,
            evidenceDefaults: defaults)
        await model.check()
        guard case .partial(_, let reachable, _, _, _) = model.state else {
            return XCTFail("expected partial, got \(model.state)")
        }
        XCTAssertEqual(reachable, [PrivilegedProbeArea.walletPasses.displayName])
        XCTAssertFalse(WalletAccessEvidence.readVerified(defaults: defaults))
    }

    /// Capability mapping: only real lease evidence decides.
    func testWriteStateFromCapabilities() {
        XCTAssertEqual(LocationWriteState.from(capabilities: [:]), .unverified)
        XCTAssertEqual(
            LocationWriteState.from(capabilities: [.write: .unknown]), .unverified)
        XCTAssertEqual(
            LocationWriteState.from(capabilities: [.write: .verified]), .verified)
        XCTAssertEqual(
            LocationWriteState.from(capabilities: [.write: .denied]), .readOnly)
        XCTAssertEqual(
            LocationWriteState.from(capabilities: [.list: .verified]), .unverified)
    }

    /// A directory a plain-path check calls unwritable must not
    /// start read-only (deadlock): it starts unverified, a real
    /// denied attempt earns read-only, and a later attempt after
    /// conditions change can still earn verified.
    @MainActor
    func testWriteStateNoDeadlockFromPlainPathCheck() async throws {
        let root = try makeTemporaryDirectory()
        let model = PrivilegedDirectoryModel(
            locationAccess: .privateDirectory(rootPath: "/private/var/mobile/Library"),
            path: "/private/var/mobile/Library",
            allowsAssumedWritable: true,
            access: FileLocationsAccessSpy(root: root)
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: root.path)
        await model.load()
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.writeState, .assumedWritable)

        let deniedError = await model.createFolder(named: "Created")
        XCTAssertNotNil(deniedError)
        XCTAssertEqual(model.writeState, .readOnly)

        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: root.path)
        let retryError = await model.createFolder(named: "Created")
        XCTAssertNil(retryError)
        XCTAssertEqual(model.writeState, .verified)
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: root.appendingPathComponent("Created").path))

        // Collision / invalid name are not write evidence: a
        // typo must not downgrade the verified state.
        let collisionError = await model.createFolder(named: "Created")
        XCTAssertNotNil(collisionError)
        XCTAssertEqual(model.writeState, .verified)
        let invalidError = await model.createTextFile(
            named: "a/b", content: "x")
        XCTAssertNotNil(invalidError)
        XCTAssertEqual(model.writeState, .verified)
        // Over-long names (ENAMETOOLONG from mkdirat/linkat)
        // indict only the name, never the directory.
        let longName = String(repeating: "a", count: 300)
        let longFolderError = await model.createFolder(named: longName)
        XCTAssertNotNil(longFolderError)
        XCTAssertEqual(model.writeState, .verified)
        let longFileError = await model.createTextFile(
            named: longName, content: "x")
        XCTAssertNotNil(longFileError)
        XCTAssertEqual(model.writeState, .verified)
    }

    /// Audit R2: profiles (flag false) never paint green on
    /// load; a denied write downgrades assumed-writable and
    /// a later reload does not repaint it green.
    @MainActor
    func testProfilesNotGreenAndDowngradeSticky() async throws {
        let root = try makeTemporaryDirectory()
        let profiles = PrivilegedDirectoryModel(
            locationAccess: .privateDirectory(
                rootPath: "/private/var/mobile/Library"),
            path: "/private/var/mobile/Library",
            allowsAssumedWritable: false,
            access: FileLocationsAccessSpy(root: root))
        await profiles.load()
        XCTAssertEqual(profiles.writeState, .unverified)

        // Gate L1: green is opt-in — omitting the flag must
        // stay grey unverified, never assumed-writable.
        let defaulted = PrivilegedDirectoryModel(
            locationAccess: .privateDirectory(
                rootPath: "/private/var/mobile/Library"),
            path: "/private/var/mobile/Library",
            access: FileLocationsAccessSpy(root: root))
        await defaulted.load()
        XCTAssertEqual(defaulted.writeState, .unverified)

        let model = PrivilegedDirectoryModel(
            locationAccess: .privateDirectory(
                rootPath: "/private/var/mobile/Library"),
            path: "/private/var/mobile/Library",
            allowsAssumedWritable: true,
            access: FileLocationsAccessSpy(root: root))
        await model.load()
        XCTAssertEqual(model.writeState, .assumedWritable)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o555], ofItemAtPath: root.path)
        let denied = await model.createFolder(named: "Nope")
        XCTAssertNotNil(denied)
        XCTAssertEqual(model.writeState, .readOnly)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755], ofItemAtPath: root.path)
        await model.load()
        XCTAssertEqual(
            model.writeState, .readOnly,
            "reload must not repaint a downgrade green")
    }
}
