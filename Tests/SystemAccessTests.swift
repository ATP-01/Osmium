import Darwin
import Foundation
import XCTest
@testable import Osmium

/// Holds a grant produced by an `openWithin` worker so the test can inspect it after the
/// caller has already given up.
private actor GrantProbe {
    private var grant: DirectoryGrant?
    private var finished = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func hold(_ grant: DirectoryGrant) { self.grant = grant }

    /// Suspends without observing cancellation, so the worker outlives the caller's timeout.
    func waitUntilFinished() async {
        if finished { return }
        await withCheckedContinuation { continuation in
            if finished {
                continuation.resume()
            } else {
                waiters.append(continuation)
            }
        }
    }

    func finish() {
        finished = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending { waiter.resume() }
    }

    var isReleased: Bool { grant?.isReleased ?? false }
}

final class SystemAccessTests: XCTestCase {
    func testRoutesDoNotSubstituteAnAppDirectory() throws {
        let url = FileManager.default.temporaryDirectory
        let resolved = try AuthorizedSystemAccess.resolve(.selectedDirectory(url), route: .auto)
        XCTAssertEqual(resolved.0, .selectedDirectory)
        XCTAssertEqual(resolved.1, url)
        for route in [AccessRoute.hotd0g, .worseQuery, .containerManager, .appGroup] {
            XCTAssertThrowsError(try AuthorizedSystemAccess.resolve(.selectedDirectory(url), route: route)) {
                XCTAssertEqual($0 as? SystemAccessError, .backendUnavailable(route))
            }
        }
        XCTAssertThrowsError(try AuthorizedSystemAccess.resolve(.appGroup(""), route: .auto)) {
            XCTAssertEqual($0 as? SystemAccessError, .groupUnavailable)
        }
        // An App Group target is never answered by a system route.
        for route in [AccessRoute.hotd0g, .worseQuery, .containerManager, .selectedDirectory] {
            XCTAssertThrowsError(
                try AuthorizedSystemAccess.resolve(.appGroup("group.atp01.osmium"), route: route)
            ) {
                XCTAssertEqual($0 as? SystemAccessError, .backendUnavailable(route))
            }
        }
    }

    func testSystemTargetsResolveToRealPaths() throws {
        let group = try AuthorizedSystemAccess.resolve(
            .systemGroup("systemgroup.com.apple.mobilegestaltcache"), route: .auto
        )
        XCTAssertEqual(group.0, .auto)
        XCTAssertEqual(
            group.1.path,
            "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache"
        )

        let passes = try AuthorizedSystemAccess.resolve(.passes, route: .auto)
        XCTAssertEqual(passes.0, .auto)
        XCTAssertEqual(passes.1.path, "/private/var/mobile/Library/Passes/Cards")

        // A manual system route keeps its own identity; it is not normalized back to auto.
        for route in [AccessRoute.hotd0g, .worseQuery, .containerManager] {
            let manual = try AuthorizedSystemAccess.resolve(.passes, route: route)
            XCTAssertEqual(manual.0, route)
            XCTAssertEqual(manual.1.path, "/private/var/mobile/Library/Passes/Cards")
        }
    }

    func testInvalidSystemGroupIdentifiers() {
        for id in ["", "systemgroup.", "group.com.apple.mobilegestaltcache",
                   "systemgroup.com.apple/../etc", "systemgroup.../etc",
                   "systemgroup.a/../../etc", "systemgroup.a\u{0}b", "systemgroup.a\\b",
                   "systemgroup.com.apple.mobilegestaltcache/../..", "systemgroup.a.",
                   "systemgroup.a\nb"] {
            XCTAssertThrowsError(
                try AuthorizedSystemAccess.resolve(.systemGroup(id), route: .auto),
                "accepted \(id.debugDescription)"
            ) {
                XCTAssertEqual($0 as? SystemAccessError, .invalidPath, "for \(id.debugDescription)")
            }
        }
        XCTAssertNoThrow(
            try AuthorizedSystemAccess.resolve(
                .systemGroup("systemgroup.com.apple.mobilegestaltcache"), route: .auto
            )
        )
    }

    func testManualRoutesAreRejectedForSystemTargets() {
        for target in [AccessTarget.systemGroup("systemgroup.com.apple.mobilegestaltcache"), .passes] {
            for route in [AccessRoute.appGroup, .selectedDirectory] {
                XCTAssertThrowsError(try AuthorizedSystemAccess.resolve(target, route: route)) {
                    XCTAssertEqual($0 as? SystemAccessError, .backendUnavailable(route))
                }
            }
        }
    }

    func testSystemTargetsRequireASandboxExtension() {
        XCTAssertTrue(AccessTarget.systemGroup("systemgroup.a").requiresSandboxExtension)
        XCTAssertTrue(AccessTarget.passes.requiresSandboxExtension)
        XCTAssertFalse(AccessTarget.appGroup("group.atp01.osmium").requiresSandboxExtension)
        XCTAssertFalse(AccessTarget.selectedDirectory(FileManager.default.temporaryDirectory)
            .requiresSandboxExtension)
    }

    func testBridgeRouteIndicesRoundTrip() {
        XCTAssertEqual(AccessRoute.auto.bridgeIndex, 0)
        XCTAssertEqual(AccessRoute.hotd0g.bridgeIndex, 1)
        XCTAssertEqual(AccessRoute.worseQuery.bridgeIndex, 2)
        XCTAssertEqual(AccessRoute.containerManager.bridgeIndex, 3)
        XCTAssertEqual(AccessRoute.appGroup.bridgeIndex, -1)
        XCTAssertEqual(AccessRoute.selectedDirectory.bridgeIndex, -1)
        for route in [AccessRoute.auto, .hotd0g, .worseQuery, .containerManager] {
            XCTAssertEqual(AccessRoute(bridgeIndex: route.bridgeIndex), route)
        }
        XCTAssertNil(AccessRoute(bridgeIndex: -1))
        XCTAssertNil(AccessRoute(bridgeIndex: 4))
        XCTAssertTrue(AccessRoute.auto.isSystemRoute)
        XCTAssertFalse(AccessRoute.appGroup.isSystemRoute)
        XCTAssertFalse(AccessRoute.selectedDirectory.isSystemRoute)
    }

    /// The bridge rejects an empty path before it reaches any system service, so this
    /// exercises the real failure mapping without depending on device capabilities.
    func testBridgeRejectsAnInvalidRequest() throws {
        let attempt = SystemAccessDiagnostics.attempt(path: "", route: .auto)
        XCTAssertLessThan(attempt.handle, 0)
        XCTAssertEqual(attempt.actualRoute, AccessRoute.auto.bridgeIndex)
        let error = try XCTUnwrap(attempt.error)
        XCTAssertEqual(error.domain, SystemAccessDiagnostics.errorDomain)
        // The numeric code is the bridge's own failure code, never a POSIX guess.
        XCTAssertEqual(error.code, Int(attempt.handle))
        XCTAssertFalse(error.localizedDescription.isEmpty)
    }

    /// A failed acquisition keeps the route, the numeric code and the readable reason.
    func testAcquisitionFailureKeepsRouteCodeAndReason() throws {
        let attempt = SystemAccessDiagnostics.attempt(path: "", route: .hotd0g)
        let mapped = try XCTUnwrap(AuthorizedSystemAccess.mapFailure(
            handle: attempt.handle, actualRoute: attempt.actualRoute, error: attempt.error
        ))
        guard case .acquisitionFailed(let route, let code, let reason) = mapped else {
            return XCTFail("expected acquisitionFailed, got \(mapped)")
        }
        XCTAssertEqual(route, .hotd0g)
        XCTAssertEqual(code, Int(attempt.handle))
        XCTAssertFalse(reason.isEmpty)
    }

    /// A failure without a reason still yields a readable, non-empty description.
    func testAcquisitionFailureWithoutReasonStillReads() {
        let mapped = AuthorizedSystemAccess.mapFailure(handle: -2, actualRoute: 1, error: nil)
        guard case .acquisitionFailed(let route, let code, let reason) = mapped else {
            return XCTFail("expected acquisitionFailed, got \(mapped)")
        }
        XCTAssertEqual(route, .hotd0g)
        XCTAssertEqual(code, -2)
        XCTAssertFalse(reason.isEmpty)
    }

    func testBridgeStatusIsReadable() {
        let status = SystemAccessDiagnostics.bridgeStatus()
        XCTAssertNotNil(status["osVersion"])
        XCTAssertNotNil(status["hotd0gSupported"])
        XCTAssertNotNil(status["containerManagerEntitled"])
        XCTAssertNotNil(status["worseQueryGroups"])
        XCTAssertNotNil(status["mobileGestaltNeedsRace"])
        // The snapshot must never carry sandbox extension material.
        for key in status.keys {
            XCTAssertFalse(key.lowercased().contains("token"), "unexpected key \(key)")
        }
    }

    func testErrorDescriptionsCarryRouteCodeAndReason() throws {
        let failure = SystemAccessError.acquisitionFailed(
            route: .hotd0g, code: -7, reason: "target inode is unknown"
        )
        let description = try XCTUnwrap(failure.errorDescription)
        XCTAssertTrue(description.contains("hotd0g"))
        XCTAssertTrue(description.contains("-7"))
        XCTAssertTrue(description.contains("target inode is unknown"))

        let unavailable = try XCTUnwrap(SystemAccessError.backendUnavailable(.worseQuery).errorDescription)
        XCTAssertTrue(unavailable.contains("worse_query"))
        XCTAssertFalse(try XCTUnwrap(SystemAccessError.posix(ENOENT).errorDescription).isEmpty)
    }

    func testDeadlineAndCancellation() async throws {
        let target = AccessTarget.selectedDirectory(FileManager.default.temporaryDirectory)
        let access = AuthorizedSystemAccess()
        do {
            _ = try await access.acquire(target, timeout: .zero)
            XCTFail("Expected timeout")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .timedOut)
        }
        let signal = AsyncSignal()
        let pending = Task {
            await signal.wait()
            return try await access.acquire(target)
        }
        pending.cancel()
        await signal.signal()
        do {
            _ = try await pending.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    func testTimeoutAndCancellationWhileOpening() async throws {
        do {
            _ = try await AuthorizedSystemAccess.openWithin(.milliseconds(20)) {
                try await Task.sleep(for: .seconds(2))
                throw SystemAccessError.groupUnavailable
            }
            XCTFail("Expected timeout")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .timedOut)
        }

        let started = AsyncSignal()
        let request = Task {
            try await AuthorizedSystemAccess.openWithin(.seconds(3)) {
                await started.signal()
                try await Task.sleep(for: .seconds(2))
                throw SystemAccessError.groupUnavailable
            }
        }
        await started.wait()
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
    }

    /// A grant that arrives after the caller settled must be released, not leaked, and a
    /// second release must be a no-op.
    func testLateGrantAfterTimeoutIsReleased() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumTests-late-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let probe = GrantProbe()
        let held = AsyncSignal()
        do {
            _ = try await AuthorizedSystemAccess.openWithin(.milliseconds(50)) {
                let grant = try DirectoryGrant(source: .selectedDirectory, url: root, directory: [])
                await probe.hold(grant)
                await held.signal()
                await probe.waitUntilFinished()
                return grant
            }
            XCTFail("Expected timeout")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .timedOut)
        }
        await held.wait()
        await probe.finish()

        var released = false
        for _ in 0..<400 where !released {
            released = await probe.isReleased
            if !released { try await Task.sleep(for: .milliseconds(5)) }
        }
        XCTAssertTrue(released, "a grant delivered after the caller gave up was leaked")
    }

    func testGrantReleaseIsIdempotent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumTests-release-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let grant = try DirectoryGrant(source: .selectedDirectory, url: root, directory: [])
        XCTAssertFalse(grant.isReleased)
        grant.release()
        XCTAssertTrue(grant.isReleased)
        grant.release()
        XCTAssertTrue(grant.isReleased)
    }

    func testFailedOpenSurfacesThePOSIXError() {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumTests-missing-\(UUID().uuidString)", isDirectory: true)
        XCTAssertThrowsError(try DirectoryGrant(source: .hotd0g, url: missing, directory: [])) {
            XCTAssertEqual($0 as? SystemAccessError, .missing)
        }
    }

    func testPOSIXMapping() {
        XCTAssertEqual(SystemAccessError.system(EPERM), .permissionDenied)
        XCTAssertEqual(SystemAccessError.system(EACCES), .permissionDenied)
        XCTAssertEqual(SystemAccessError.system(ENOENT), .missing)
        XCTAssertEqual(SystemAccessError.system(ELOOP), .invalidPath)
        XCTAssertEqual(SystemAccessError.system(ENOSPC), .noSpace)
        XCTAssertEqual(SystemAccessError.system(EIO), .posix(EIO))
    }

    func testReadOnlyExpiryAndSymlink() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }
        let access = AuthorizedSystemAccess()
        let target = AccessTarget.selectedDirectory(h.tempRoot)
        let lease = try await access.acquire(target, directory: ["WriteValidation"])
        let initial = await lease.capabilities
        XCTAssertTrue(initial.values.allSatisfy { $0 == .unknown })
        for name in ["", ".", "..", "/file", "a/b", "a\0b", ".osmium-stage-x"] {
            XCTAssertThrowsError(try lease.validateRelativePath(name))
        }
        let link = lease.workspaceRootURL.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: h.tempRoot)
        do {
            _ = try await lease.read("link")
            XCTFail("Followed link")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .invalidPath)
        }
        do {
            _ = try await lease.writeStagedFile(data: Data(), transactionID: UUID())
            XCTFail("Unexpected write")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .permissionDenied)
        }
        await access.release(lease)
        await lease.close()
        do {
            _ = try await lease.list()
            XCTFail("Closed lease")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .closed)
        }

        let short = try await access.acquire(target, lifetime: .milliseconds(1))
        try await Task.sleep(for: .milliseconds(10))
        do {
            _ = try await short.list()
            XCTFail("Expired lease")
        } catch let error as SystemAccessError {
            XCTAssertEqual(error, .expired)
        }
    }

    func testTransactionBackupReopenAndRestore() async throws {
        let h = try TestHarness()
        defer { h.cleanup() }
        let access = AuthorizedSystemAccess()
        let root = h.tempRoot.appendingPathComponent("Selected", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        let name = "file.bin"
        let asset = Asset.validationFile(relativePath: name)
        let url = root.appendingPathComponent(name)
        let original = Data()
        try original.write(to: url)
        let updated = Data(repeating: 42, count: 131073)
        let lease = try await access.acquire(.selectedDirectory(root), actions: Set(AccessAction.allCases))
        let useCase = WriteValidationUseCase(
            fileSystem: lease, blobStore: h.blobStore, versionStore: h.versionStore,
            taskStore: h.taskStore, journalStore: h.journalStore, coordinator: h.coordinator
        )
        let receipt = try await useCase.writeFile(plan: WritePlan(
            asset: asset, relativePath: name, expectedBaseExisted: true,
            expectedBaseHash: TextDiffEngine.sha256Hex(original), newContent: updated
        ))
        let journal = try await h.journalStore.journal(id: receipt.transactionID)
        XCTAssertEqual(journal?.phase, .completed)
        let backup = try await h.versionStore.version(id: receipt.backupVersionID)
        XCTAssertEqual(backup?.contentDigest, TextDiffEngine.sha256Hex(original))
        let entries = try await lease.listValidationFiles()
        XCTAssertEqual(entries.map(\.relativePath), [name])
        XCTAssertEqual(entries.first?.bytes, Int64(updated.count))
        let observer = try await access.acquire(.selectedDirectory(root))
        let persisted = try await observer.read(name)
        XCTAssertEqual(persisted, updated)
        await observer.close()
        _ = try await useCase.restoreVersion(plan: RestorePlan(
            asset: asset, relativePath: name, targetVersionID: receipt.backupVersionID,
            expectedBaseExisted: true, expectedBaseHash: receipt.verifiedHash
        ))
        XCTAssertEqual(try Data(contentsOf: url), original)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [name])
        await lease.close()
    }
    func testAcquireGateSerializesAndWaiterCancellation() async throws {
        let gate = AcquireGate()
        let counter = ConcurrencyCounter()
        // Ten concurrent slot holders must never overlap.
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<10 {
                group.addTask {
                    try? await gate.withSlot {
                        await counter.enter()
                        try? await Task.sleep(for: .milliseconds(20))
                        await counter.leave()
                    }
                }
            }
        }
        let peak = await counter.peak
        XCTAssertEqual(peak, 1)

        // A cancelled waiter throws without disturbing the holder.
        try await gate.acquire()
        let waiter = Task { try await gate.acquire() }
        try await Task.sleep(for: .milliseconds(30))
        waiter.cancel()
        do {
            try await waiter.value
            XCTFail("cancelled waiter should throw")
        } catch is CancellationError {
        }
        await gate.release()
        // Gate still usable afterwards.
        try await gate.withSlot {}
    }

    func testAncestorGrantCacheHitAvoidsDaemonAndRefcounts() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("AncestorCacheTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("Sub", isDirectory: true),
            withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let cache = AncestorGrantCache()
        let grant = try DirectoryGrant(source: .hotd0g, url: root, directory: [])
        cache.store(grant, for: root.path, route: .hotd0g)
        grant.release()
        XCTAssertFalse(grant.isReleased, "cache retain must keep grant alive")

        // Route mismatch misses; auto hits.
        XCTAssertNil(cache.retainedGrant(for: root.path, route: .worseQuery))
        let hit = try XCTUnwrap(cache.retainedGrant(for: root.path, route: .auto))
        let child = try DirectoryGrant(parent: hit, directory: ["Sub"])
        XCTAssertEqual(child.root.path, root.appendingPathComponent("Sub").path)
        child.release()
        XCTAssertFalse(grant.isReleased, "cache still holds the ancestor")
        cache.removeAll()
        XCTAssertTrue(grant.isReleased, "last retain released closes the grant")
    }

    func testFreshRootChildCloseKeepsCachedGrantForSequentialReuse() throws {
        // Production fresh-root sequence: creator retain transfers to
        // the child, cache holds its own. Closing the first lease
        // must not kill the cached grant (stage-2 P1 regression:
        // an extra root.release() shared one retain between cache
        // and child, so sequential reuse always missed).
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("FreshRootTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = AncestorGrantCache()
        let grant = try DirectoryGrant(source: .hotd0g, url: root, directory: [])
        cache.store(grant, for: root.path, route: .hotd0g)
        let child = try DirectoryGrant(parent: grant, directory: [])
        child.release()
        XCTAssertFalse(grant.isReleased, "cache retain survives first lease close")
        let hit = try XCTUnwrap(cache.retainedGrantCovering(path: root.path, route: .auto),
                                "sequential acquire must hit the cache")
        hit.grant.release()
        cache.removeAll()
        XCTAssertTrue(grant.isReleased)
    }

    func testChildGrantFailureDoesNotDoubleReleaseParent() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ChildFailTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = AncestorGrantCache()
        let grant = try DirectoryGrant(source: .hotd0g, url: root, directory: [])
        cache.store(grant, for: root.path, route: .hotd0g)
        grant.release()
        // Child walk fails: caller releases its retain exactly once;
        // the cached ancestor must survive (regression: init(parent:)
        // also released, closing the cached grant early).
        let hit = try XCTUnwrap(cache.retainedGrant(for: root.path, route: .auto))
        XCTAssertThrowsError(try DirectoryGrant(parent: hit, directory: ["Missing"]))
        hit.release()
        XCTAssertFalse(grant.isReleased)
        cache.removeAll()
        XCTAssertTrue(grant.isReleased)
    }

    func testDescriptorExhaustionClassification() {
        // EMFILE/ENFILE from an ancestor walk must not fall
        // through to a fresh daemon acquire (stage 11).
        for code: Int32 in [24, 23] {  // EMFILE, ENFILE
            XCTAssertTrue(AuthorizedSystemAccess
                .isDescriptorExhaustion(SystemAccessError.posix(code)))
        }
        XCTAssertFalse(AuthorizedSystemAccess
            .isDescriptorExhaustion(SystemAccessError.posix(13)))  // EACCES
        XCTAssertFalse(AuthorizedSystemAccess
            .isDescriptorExhaustion(SystemAccessError.permissionDenied))
    }

    func testAncestorCoverageAndNegativeCache() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("CoverageTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("A/B", isDirectory: true),
            withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        let cache = AncestorGrantCache()
        let grant = try DirectoryGrant(source: .hotd0g, url: root, directory: [])
        cache.store(grant, for: root.path, route: .hotd0g)
        grant.release()
        let hit = try XCTUnwrap(cache.retainedGrantCovering(
            path: root.appendingPathComponent("A/B").path, route: .auto))
        XCTAssertEqual(hit.relative, ["A", "B"])
        hit.grant.release()
        XCTAssertNil(cache.retainedGrantCovering(
            path: root.path + "Sibling", route: .auto))
        // Negative cache: stored refusal served under any route
        // spelling; MG path is two-strike (first failure retryable,
        // second negative-cached).
        let error = SystemAccessError.acquisitionFailed(route: .hotd0g, code: -2, reason: "x")
        cache.storeFailure(error, for: "/private/var/mobile/Library", route: .auto)
        XCTAssertEqual(
            cache.negativeError(for: "/private/var/mobile/Library", route: .hotd0g), error)
        let mgPath = "/private/var/containers/Shared/SystemGroup/systemgroup.com.apple.mobilegestaltcache"
        cache.storeFailure(error, for: mgPath, route: .auto)
        XCTAssertNil(cache.negativeError(for: mgPath, route: .auto))
        cache.storeFailure(error, for: mgPath, route: .auto)
        XCTAssertEqual(cache.negativeError(for: mgPath, route: .auto), error)
        cache.removeAll()
    }
}

private actor ConcurrencyCounter {
    private var current = 0
    private(set) var peak = 0
    func enter() { current += 1; peak = max(peak, current) }
    func leave() { current -= 1 }
}
