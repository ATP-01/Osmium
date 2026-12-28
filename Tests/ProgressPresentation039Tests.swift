import Foundation
import XCTest
@testable import Osmium

/// 0.3.9: real progress counts + throttling, localized failure
/// presentation, carrier learning order, profiles entry
/// removal, MobileGestalt compatibility matrix.
final class ProgressPresentation039Tests: XCTestCase {

    // MARK: - Progress values

    func testDeterminateRequiresRealTotal() {
        XCTAssertFalse(CacheOperationProgress(
            stage: .listingContainers).isDeterminate)
        XCTAssertFalse(CacheOperationProgress(
            stage: .measuringCaches, completed: 0, total: 0)
            .isDeterminate)
        XCTAssertFalse(CacheOperationProgress(
            stage: .measuringCaches, completed: 6, total: 5)
            .isDeterminate)
        XCTAssertTrue(CacheOperationProgress(
            stage: .measuringCaches, completed: 5, total: 5)
            .isDeterminate)
    }

    func testPlainScanProgressMonotonicAndFinal() {
        let instances = (0..<5).map { index in
            AppInstance(
                bundleID: "com.example.app\(index)",
                displayName: "App \(index)",
                origin: .native,
                dataContainerPath:
                    "/private/var/mobile/Containers/Data/Application/"
                    + UUID().uuidString)
        }
        final class Box: @unchecked Sendable {
            var events: [CacheOperationProgress] = []
        }
        let box = Box()
        _ = CacheScanner().scan(
            instances: instances,
            onProgress: { box.events.append($0) })
        let measuring = box.events.filter {
            $0.stage == .measuringCaches
        }
        XCTAssertFalse(measuring.isEmpty)
        let completed = measuring.compactMap(\.completed)
        XCTAssertEqual(completed, completed.sorted(),
                       "progress must never go backwards")
        XCTAssertTrue(measuring.allSatisfy { $0.total == 5 })
        XCTAssertEqual(measuring.last?.completed, 5)
    }

    func testThrottlerCoalescesAndAlwaysPublishesFinal() {
        final class Box: @unchecked Sendable {
            var published: [CacheOperationProgress] = []
            var instant = ContinuousClock.now
        }
        let box = Box()
        let throttler = CacheProgressThrottler(
            interval: .milliseconds(100),
            now: { box.instant },
            publish: { progress, _ in box.published.append(progress) })
        // 419 rapid events inside one window: first publishes,
        // the rest coalesce, final value always publishes.
        for done in 0...419 {
            throttler.submit(CacheOperationProgress(
                stage: .identifyingContainers,
                completed: done, total: 419))
        }
        XCTAssertEqual(box.published.first?.completed, 0)
        XCTAssertEqual(box.published.last?.completed, 419)
        XCTAssertLessThan(box.published.count, 10)
        // Stage change publishes immediately even in-window.
        throttler.submit(CacheOperationProgress(
            stage: .measuringCaches, completed: 0, total: 419))
        XCTAssertEqual(box.published.last?.stage, .measuringCaches)
        // After cancel-freeze and invalidate, nothing publishes.
        let count = box.published.count
        throttler.stopAccepting()
        throttler.submit(CacheOperationProgress(
            stage: .measuringCaches, completed: 419, total: 419))
        throttler.invalidate()
        throttler.submit(CacheOperationProgress(
            stage: .cleaningEntries, completed: 1, total: 1))
        XCTAssertEqual(box.published.count, count)
    }

    // MARK: - Error presentation

    func testRefusedSystemGroupIsOutOfScopeNotSigning() {
        let error = SystemAccessError.acquisitionFailed(
            route: .auto, code: -5,
            reason: "the daemon refused the bookmark")
        let presentation = SystemAccessErrorPresentation.present(
            error,
            target: .systemGroup(
                identifier: "systemgroup.example",
                rootPath: "/private/var/containers/Shared/SystemGroup/systemgroup.example"))
        XCTAssertEqual(presentation.category, .outOfScope)
        XCTAssertTrue(presentation.isHardRefusal)
        XCTAssertTrue(
            presentation.technicalDetail.contains("code -5"))
        XCTAssertNotEqual(
            presentation.headline, presentation.technicalDetail)
        // Headline is the localized refusal, never the raw
        // English diagnostic (en copy itself says "daemon
        // refused", so assert identity with the localized
        // string, not absence of that phrase).
        XCTAssertEqual(
            presentation.headline,
            NSLocalizedString("files.error.refused", comment: ""))
        XCTAssertFalse(
            presentation.headline.contains(
                "the daemon refused the bookmark"))
        XCTAssertFalse(presentation.headline.contains("code -5"))
    }

    func testTransientCodesClassifyTransient() {
        for code in [-2, -6, -10, -44] {
            let presentation = SystemAccessErrorPresentation
                .present(SystemAccessError.acquisitionFailed(
                    route: .hotd0g, code: code, reason: "x"))
            XCTAssertTrue(presentation.isTransient, "code \(code)")
        }
        XCTAssertTrue(SystemAccessErrorPresentation.present(
            SystemAccessError.timedOut).isTransient)
        XCTAssertTrue(SystemAccessErrorPresentation.present(
            SystemAccessError.permissionDenied).isHardRefusal)
    }

    func testBundleIDHintOnlyOnGlobalHardRefusal() {
        let target = FileLocationAccess.privateDirectory(
            rootPath: "/private/var/mobile/Library/Preferences")
        XCTAssertFalse(SystemAccessErrorPresentation
            .showsBundleIDHint(
                target: target,
                bannerState: .granted(routeName: "Auto"),
                currentFailureIsHardRefusal: true))
        XCTAssertFalse(SystemAccessErrorPresentation
            .showsBundleIDHint(
                target: target, bannerState: nil,
                currentFailureIsHardRefusal: true))
        XCTAssertTrue(SystemAccessErrorPresentation
            .showsBundleIDHint(
                target: target,
                bannerState: .notGranted(message: "x"),
                currentFailureIsHardRefusal: true))
        // Stale all-denied banner + transient/missing failure
        // on this page: no reinstall prescription.
        XCTAssertFalse(SystemAccessErrorPresentation
            .showsBundleIDHint(
                target: target,
                bannerState: .notGranted(message: "x"),
                currentFailureIsHardRefusal: false))
        XCTAssertFalse(SystemAccessErrorPresentation
            .showsBundleIDHint(
                target: .systemGroup(
                    identifier: "systemgroup.example",
                    rootPath: "/x"),
                bannerState: .notGranted(message: "x"),
                currentFailureIsHardRefusal: true))
    }

    func testInstalledAppsFailureDegradation() {
        let refused = SystemAccessError.acquisitionFailed(
            route: .auto, code: -5, reason: "refused")
        let hard = InstalledAppsModel.failurePresentation(
            failures: [refused, refused, refused])
        XCTAssertEqual(hard.category, .outOfScope)
        XCTAssertTrue(hard.technicalDetail.contains("code -5"))
        let transient = InstalledAppsModel.failurePresentation(
            failures: [SystemAccessError.acquisitionFailed(
                route: .auto, code: -2, reason: "no answer")])
        XCTAssertTrue(transient.isTransient)
        // One hard refusal plus candidates that held no
        // store is not "all 3 locations refused" (gate
        // stage 2): neutral, not the denied verdict.
        let partial = InstalledAppsModel.failurePresentation(
            failures: [refused], candidateCount: 3)
        XCTAssertEqual(partial.category, .filesystem)
    }

    func testInstalledAppsContainerWalkNotTruncated() {
        // Gate stage 7: prefix(256) with the capped count
        // as the progress total showed a fake 256/256 and
        // could cut lsd's container out of the walk. Every
        // listed directory is work; files are not.
        var entries: [AccessEntry] = []
        for index in 0..<300 {
            entries.append(AccessEntry(
                file: WorkspaceFileEntry(
                    relativePath: "container-\(index)",
                    bytes: 0, modifiedAt: Date()),
                isDirectory: true))
            entries.append(AccessEntry(
                file: WorkspaceFileEntry(
                    relativePath: "file-\(index)",
                    bytes: 0, modifiedAt: Date()),
                isDirectory: false))
        }
        let containers = InstalledAppsModel
            .internalDaemonContainers(from: entries)
        XCTAssertEqual(containers.count, 300)
        XCTAssertEqual(
            containers.last?.file.relativePath, "container-299")
    }

    func testIdentityNoteDistinguishesRowSets() {
        let lockedOnly = AppToolboxService.identityNote(
            listed: 419, unidentifiedRows: 5, unreadableNoRow: 0)
        let both = AppToolboxService.identityNote(
            listed: 419, unidentifiedRows: 5, unreadableNoRow: 2)
        XCTAssertTrue(lockedOnly.contains("419"))
        XCTAssertTrue(lockedOnly.contains("5"))
        XCTAssertNotEqual(lockedOnly, both)
        XCTAssertTrue(both.contains("2"))
    }

    // MARK: - Profiles entry removed

    func testProfilesEntryRemovedFromCatalog() {
        let locations = FileLocationCatalog.locations(
            documentsRootURL: URL(fileURLWithPath: "/tmp/docs"),
            appGroupIdentifier: "group.example",
            appGroupContainerURL: nil)
        XCTAssertFalse(locations.contains {
            $0.id == "configuration-profiles-container"
        })
        XCTAssertEqual(
            FileLocationsModel.onDemandProbeIDs, ["installed-apps"])
    }

    // MARK: - Carrier learning

    func testCarrierOrderingPromotesProvenDemotesRefused() {
        let ordered = GXHotd0gAccess.orderedCarrierAnchors(
            ["root", "documents", "caches"],
            scores: ["documents": 3, "root": -2])
        XCTAssertEqual(ordered, ["documents", "caches", "root"])
        // Ties keep original preference order.
        XCTAssertEqual(
            GXHotd0gAccess.orderedCarrierAnchors(
                ["a", "b", "c"], scores: [:]),
            ["a", "b", "c"])
    }

    func testCarrierScoreOutcomes() {
        XCTAssertEqual(
            GXHotd0gAccess.updatedCarrierScore(0, afterOutcome: .success), 3)
        XCTAssertEqual(
            GXHotd0gAccess.updatedCarrierScore(0, afterOutcome: .refused), -2)
        // Discard (token resolved to the carrier itself, e.g.
        // .GlobalPreferences via Caches) is never a success.
        XCTAssertEqual(
            GXHotd0gAccess.updatedCarrierScore(0, afterOutcome: .discarded), 0)
        XCTAssertEqual(
            GXHotd0gAccess.updatedCarrierScore(5, afterOutcome: .transient), 5)
    }

    // MARK: - MobileGestalt matrix

    private var iphone13Pro: DeviceEnvironment {
        DeviceEnvironment(
            osMajor: 27, iPhoneMajor: 14, osMinor: 3,
            machineIdentifier: "iPhone14,2")
    }

    func testGestaltMatrixIPhone13Pro() {
        let env = iphone13Pro
        func verdict(_ id: String) -> GestaltCompatibility {
            GestaltCompatibilityMatrix.verdict(
                capabilityID: id, environment: env)
        }
        XCTAssertTrue(verdict("displayPort").isUnsupported)
        XCTAssertTrue(verdict("aod").isUnsupported)
        for id in ["siriAIMode", "audioIntelligence",
                   "personalTranslator", "photosCleanUp",
                   "handwritingSynthesis"] {
            XCTAssertTrue(verdict(id).isUnsupported, id)
        }
        // Always-listening Hey Siri hardware predates Apple
        // Intelligence: unknown on a 13 Pro, never
        // unsupported (gate stage 2).
        XCTAssertTrue(verdict("alwaysListeningSiri").isUnknown)
        XCTAssertTrue(verdict("pwm").isUnknown)
        XCTAssertTrue(verdict("stageManager").isUnknown)
        XCTAssertTrue(verdict("siriOnDevice").isUnknown)
        // Software flags: compatible, no mark.
        for id in ["internal", "storage", "srd",
                   "internalSettings"] {
            XCTAssertFalse(verdict(id).isUnsupported, id)
            XCTAssertFalse(verdict(id).isUnknown, id)
        }
        XCTAssertEqual(verdict("bootChime"), .compatible(noteKey: nil))
    }

    func testGestaltMatrixNewerHardwareCompatible() {
        let env = DeviceEnvironment(
            osMajor: 27, iPhoneMajor: 16, osMinor: 3,
            machineIdentifier: "iPhone16,1")
        XCTAssertEqual(
            GestaltCompatibilityMatrix.verdict(
                capabilityID: "displayPort", environment: env),
            .compatible(noteKey: nil))
        XCTAssertEqual(
            GestaltCompatibilityMatrix.verdict(
                capabilityID: "audioIntelligence", environment: env),
            .compatible(noteKey: nil))
    }

    func testGestaltMatrixAIOSFloors() {
        // Gate stage 6: "ai" and Photos Clean Up shipped
        // with Apple Intelligence in iOS 18; the shared
        // iOS 26 gate falsely marked them unsupported on
        // iOS 18-25. The rest of the group keeps its floor.
        func verdict(_ id: String, _ os: Int)
            -> GestaltCompatibility {
            GestaltCompatibilityMatrix.verdict(
                capabilityID: id,
                environment: DeviceEnvironment(
                    osMajor: os, iPhoneMajor: 16,
                    machineIdentifier: "iPhone16,1"))
        }
        for id in ["ai", "photosCleanUp"] {
            XCTAssertEqual(
                verdict(id, 18), .compatible(noteKey: nil), id)
            XCTAssertEqual(
                verdict(id, 25), .compatible(noteKey: nil), id)
            XCTAssertEqual(
                verdict(id, 17),
                .unsupported(
                    reasonKey:
                        "tweaks.gestalt.compat.needs_ios18"), id)
        }
        for id in ["siriAIMode", "personalTranslator",
                   "handwritingSynthesis"] {
            XCTAssertEqual(
                verdict(id, 25),
                .unsupported(
                    reasonKey:
                        "tweaks.gestalt.compat.needs_ios26"), id)
            XCTAssertEqual(
                verdict(id, 26), .compatible(noteKey: nil), id)
        }
        XCTAssertEqual(
            verdict("audioIntelligence", 26),
            .unsupported(
                reasonKey: "tweaks.gestalt.compat.needs_ios27"))
        // Hardware still gates below the OS floor's reach:
        // iOS 18 on A16 cannot run the models.
        XCTAssertEqual(
            GestaltCompatibilityMatrix.verdict(
                capabilityID: "ai",
                environment: DeviceEnvironment(
                    osMajor: 18, iPhoneMajor: 15,
                    machineIdentifier: "iPhone15,4")),
            .unsupported(
                reasonKey: "tweaks.gestalt.compat.ai_hardware"))
    }

    func testDeviceFamiliesHumanized() throws {
        XCTAssertEqual(
            GestaltCompatibilityMatrix.deviceFamiliesText(
                try PlistTypedValue.array([NSNumber(value: 1)])),
            "iPhone")
        XCTAssertEqual(
            GestaltCompatibilityMatrix.deviceFamiliesText(
                try PlistTypedValue.array([
                    NSNumber(value: 1), NSNumber(value: 2)])),
            "iPhone + iPad")
        XCTAssertNil(
            GestaltCompatibilityMatrix.deviceFamiliesText(
                try PlistTypedValue.array([NSNumber(value: 3)])))
        XCTAssertNil(
            GestaltCompatibilityMatrix.deviceFamiliesText(
                .integer(1)))
        XCTAssertEqual(
            GestaltCompatibilityMatrix.deviceFamiliesText(
                try PlistTypedValue.array([
                    NSNumber(value: 1), NSNumber(value: 1)])),
            "iPhone")
    }

    // MARK: - agy 0.3.9 audit fixes

    func testErrorCodesDispatchByRoute() {
        func present(
            _ route: AccessRoute, _ code: Int
        ) -> SystemAccessErrorPresentation {
            SystemAccessErrorPresentation.present(
                SystemAccessError.acquisitionFailed(
                    route: route, code: code, reason: "x"))
        }
        // worse_query -2/-6 are library/token failures, not
        // VoiceShortcuts stalls: hard scope, never transient.
        for code in [-1, -2, -5, -6] {
            let p = present(.worseQuery, code)
            XCTAssertTrue(p.isHardRefusal, "worse \(code)")
            XCTAssertFalse(p.isTransient, "worse \(code)")
        }
        // hotd0g codes that used to fall into generic.
        for code in [-1, -3, -4, -7, -9] {
            XCTAssertTrue(
                present(.hotd0g, code).isHardRefusal,
                "hotd0g \(code)")
        }
        // SystemGroup range.
        XCTAssertTrue(present(.containerManager, -23).isHardRefusal)
        for code in [-21, -22] {
            XCTAssertTrue(
                present(.containerManager, code).isHardRefusal)
        }
        for code in [-24, -25] {
            XCTAssertTrue(
                present(.containerManager, code).isTransient)
        }
        // MG token range.
        for code in [-40, -41, -42, -43, -45, -47] {
            XCTAssertTrue(present(.auto, code).isHardRefusal,
                          "mg \(code)")
        }
        XCTAssertTrue(present(.auto, -46).isTransient)
        // Consume codes: presentation and isTransient agree.
        for code in [-8, -24, -25, -44, -46] {
            XCTAssertTrue(present(.auto, code).isTransient)
            XCTAssertTrue(PrivilegedAccessModel.isTransient(
                SystemAccessError.acquisitionFailed(
                    route: .auto, code: code, reason: "x")),
                "isTransient \(code)")
        }
        // backendUnavailable is scope, not transient.
        let backend = SystemAccessErrorPresentation.present(
            SystemAccessError.backendUnavailable(.worseQuery))
        XCTAssertEqual(backend.category, .outOfScope)
        XCTAssertFalse(backend.isTransient)
        // alertText is headline-based, never the raw detail.
        let refused = present(.hotd0g, -5)
        XCTAssertTrue(refused.alertText.hasPrefix(refused.headline))
        XCTAssertFalse(refused.alertText.contains("reason"))
    }

    func testGestaltMatrixExactModels() {
        func verdict(
            _ id: String, _ machine: String, _ major: Int?
        ) -> GestaltCompatibility {
            GestaltCompatibilityMatrix.verdict(
                capabilityID: id,
                environment: DeviceEnvironment(
                    osMajor: 27, iPhoneMajor: major, osMinor: 3,
                    machineIdentifier: machine))
        }
        // iPhone 15 / 15 Plus: no AOD panel, DisplayPort yes,
        // no Apple Intelligence.
        for machine in ["iPhone15,4", "iPhone15,5"] {
            XCTAssertTrue(verdict("aod", machine, 15).isUnsupported)
            XCTAssertTrue(
                verdict("aodVibrancy", machine, 15).isUnsupported)
            XCTAssertEqual(
                verdict("displayPort", machine, 15),
                .compatible(noteKey: nil))
            XCTAssertTrue(verdict("ai", machine, 15).isUnsupported)
        }
        // iPhone 16 / 16 Plus: A18 AI yes, AOD no, DP yes.
        for machine in ["iPhone17,3", "iPhone17,4"] {
            XCTAssertTrue(verdict("aod", machine, 17).isUnsupported)
            XCTAssertTrue(
                verdict("aodFlipbook", machine, 17).isUnsupported)
            XCTAssertEqual(
                verdict("displayPort", machine, 17),
                .compatible(noteKey: nil))
            XCTAssertEqual(
                verdict("ai", machine, 17),
                .compatible(noteKey: nil))
        }
        // iPhone 16e: AI yes, AOD no, DisplayPort no.
        XCTAssertTrue(
            verdict("aodHighLuminance", "iPhone17,5", 17)
                .isUnsupported)
        XCTAssertTrue(
            verdict("displayPort", "iPhone17,5", 17).isUnsupported)
        XCTAssertEqual(
            verdict("ai", "iPhone17,5", 17),
            .compatible(noteKey: nil))
        // 14 Pro panel + iPad + 13 Pro ai master switch.
        // Compatible AOD keeps the burn-in caption.
        XCTAssertEqual(
            verdict("aod", "iPhone15,2", 15),
            .compatible(noteKey: "tweaks.gestalt.burn_in"))
        // 14 Pro pair is Lightning: no DisplayPort path,
        // despite sharing identifier major 15 with the
        // USB-C iPhone 15 family (gate stage 2).
        for machine in ["iPhone15,2", "iPhone15,3"] {
            XCTAssertTrue(
                verdict("displayPort", machine, 15)
                    .isUnsupported, machine)
        }
        XCTAssertTrue(verdict("aod", "iPad14,5", nil).isUnsupported)
        XCTAssertTrue(verdict("ai", "iPhone14,2", 14).isUnsupported)
    }

    func testThrottlerSequencesAreMonotonic() {
        final class Box: @unchecked Sendable {
            var sequences: [UInt64] = []
            var instant = ContinuousClock.now
        }
        let box = Box()
        let throttler = CacheProgressThrottler(
            interval: .milliseconds(100),
            now: { box.instant },
            publish: { _, sequence in
                box.sequences.append(sequence)
            })
        for done in 0...10 {
            throttler.submit(CacheOperationProgress(
                stage: .measuringCaches, completed: done,
                total: 10))
        }
        XCTAssertEqual(box.sequences, box.sequences.sorted())
        XCTAssertEqual(
            Set(box.sequences).count, box.sequences.count)
    }

    func testReportUnscannedScopeAndCleanableCount() {
        func entry(
            _ id: String, limited: Bool = false,
            excluded: Bool = false, verified: Bool = true
        ) -> CacheScanEntry {
            CacheScanEntry(
                id: id, kind: .appCacheAndTemp, instanceID: id,
                bundleID: "com.example.\(id)", displayName: id,
                containerPath: "/x/\(id)", containerIdentity: nil,
                targetSnapshots: [], cacheLogicalBytes: 0,
                cacheAllocatedBytes: 0, tempLogicalBytes: 0,
                tempAllocatedBytes: 0, cacheKnown: true,
                tempKnown: true, limited: limited,
                excluded: excluded, selectedByDefault: false,
                identityVerified: verified)
        }
        let report = CacheScanReport(
            entries: [
                entry("a"), entry("b", limited: true),
                entry("c", excluded: true),
                entry("d", verified: false)
            ],
            checkedContainers: 419, limitedContainers: 7,
            excludedCount: 1, totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false,
            hasUnscannedScope: false)
        XCTAssertFalse(report.hasUnscannedScope)
        XCTAssertEqual(report.cleanableEntryCount, 1)
        // Default is conservative: incomplete without a
        // structured verdict reads as unscanned.
        let legacy = CacheScanReport(
            entries: [], checkedContainers: 0,
            limitedContainers: 0, excludedCount: 0,
            totalReclaimableLogicalBytes: 0,
            totalReclaimableAllocatedBytes: 0,
            completed: false, cancelled: false)
        XCTAssertTrue(legacy.hasUnscannedScope)
    }

    // MARK: - Gate stage 4 fixes

    func testGestaltMatrixOSVersionGates() {
        func verdict(
            _ id: String, osMajor: Int
        ) -> GestaltCompatibility {
            GestaltCompatibilityMatrix.verdict(
                capabilityID: id,
                environment: DeviceEnvironment(
                    osMajor: osMajor, iPhoneMajor: 16,
                    machineIdentifier: "iPhone16,1"))
        }
        // audioIntelligence is an iOS 27 capability: the
        // shared iOS 26 AI gate called it compatible on
        // iOS 26 (gate stage 4).
        XCTAssertTrue(
            verdict("audioIntelligence", osMajor: 26)
                .isUnsupported)
        XCTAssertEqual(
            verdict("audioIntelligence", osMajor: 27),
            .compatible(noteKey: nil))
        // Liquid Glass low-power rendering is iOS 26+.
        XCTAssertTrue(
            verdict("liquidGlass", osMajor: 18).isUnsupported)
        XCTAssertEqual(
            verdict("liquidGlass", osMajor: 26),
            .compatible(noteKey: nil))
    }

    func testTransientDispatchAgreesWithPresentationByRoute() {
        func error(
            _ route: AccessRoute, _ code: Int
        ) -> SystemAccessError {
            .acquisitionFailed(
                route: route, code: code, reason: "x")
        }
        // worse_query -2/-6: hard scope in presentation,
        // not transient for probe stop-round either.
        for code in [-2, -6] {
            XCTAssertFalse(PrivilegedAccessModel.isTransient(
                error(.worseQuery, code)), "worse \(code)")
            XCTAssertFalse(
                PrivilegedAccessModel.isDaemonNotAnswering(
                    error(.worseQuery, code)), "worse \(code)")
            XCTAssertTrue(PrivilegedAccessModel.isTransient(
                error(.hotd0g, code)), "hotd0g \(code)")
        }
        // MG range can arrive on the worse_query route via
        // the MobileGestalt path and stays transient.
        XCTAssertTrue(PrivilegedAccessModel.isTransient(
            error(.worseQuery, -44)))
        XCTAssertTrue(PrivilegedAccessModel.isTransient(
            error(.worseQuery, -46)))
        // Structural-root refusal (-9) is outside-scope on
        // every route, never a retry-later timeout.
        for route in [AccessRoute.auto, .hotd0g, .worseQuery] {
            let presentation = SystemAccessErrorPresentation
                .present(error(route, -9))
            XCTAssertEqual(presentation.category, .outOfScope)
            XCTAssertFalse(presentation.isTransient)
            XCTAssertFalse(PrivilegedAccessModel.isTransient(
                error(route, -9)))
        }
    }
}
