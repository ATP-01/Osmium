// SPDX-License-Identifier: GPL-3.0-only
import Foundation
import XCTest
@testable import Osmium

final class LayoutIconMultisetTests: XCTestCase {
    private var env: AppearanceTestEnv!

    override func setUpWithError() throws {
        try super.setUpWithError()
        env = try AppearanceTestEnv(name: "IconMultiset")
    }

    override func tearDownWithError() throws {
        env?.cleanup()
        env = nil
        try super.tearDownWithError()
    }

    func testIconMultisetPreservedAcrossGroupSortDissolveWithWidgetsAndDock() async throws {
        let smartStackWidget: [String: Any] = [
            "displayName": "Smart Stack",
            "gridSize": "medium",
            "iconLists": [["widget-inner-a", "widget-inner-b"]],
            "listType": "stack"
        ]
        let standardWidget: [String: Any] = [
            "gridSize": "small",
            "elementType": "widget",
            "widgetIdentifier": "com.apple.weather.widget"
        ]
        let existingFolder: [String: Any] = [
            "displayName": "Social",
            "listType": "folder",
            "iconLists": [["com.tencent.xin", "com.tencent.mqq"]]
        ]
        let page0: [Any] = [
            smartStackWidget,
            "com.apple.camera",
            "com.apple.Music",
            "com.apple.weather",
            existingFolder
        ]
        let page1: [Any] = [
            standardWidget,
            "com.apple.Maps",
            "com.apple.mobilenotes",
            "com.apple.calculator"
        ]
        let dock = ["com.apple.mobilephone", "com.apple.mobilesafari"]

        _ = try env.writeIconState(pages: [page0, page1], dock: dock, includeDesired: true)
        let iconURL = env.springBoardDir.appendingPathComponent("IconState.plist")
        let desiredURL = env.springBoardDir.appendingPathComponent("DesiredIconState.plist")
        let initialDict = try env.readPlistDictionary(at: iconURL)
        let initialMultiset = IconLayoutEngine.allAppMultiset(in: initialDict)

        let repository = LayoutRepository(
            authorizer: env.authorizer,
            storageDirectory: env.layoutStorageDir,
            persistence: env.persistence
        )

        // Adversarial grouping plan: contains duplicate bundle IDs and a phantom app not on disk.
        let groupPlan = LayoutPlan(
            action: .group,
            dissolveFolders: true,
            selectedPages: [0, 1],
            folders: [
                LayoutFolderPlan(name: "Tools", apps: [
                    HomeScreenApp(bundleID: "com.apple.calculator", displayName: "Calculator"),
                    HomeScreenApp(bundleID: "com.apple.calculator", displayName: "Calculator Duplicate"),
                    HomeScreenApp(bundleID: "com.fake.nonexistent", displayName: "Phantom"),
                    HomeScreenApp(bundleID: "com.apple.weather", displayName: "Weather")
                ]),
                LayoutFolderPlan(name: "MediaAndChat", apps: [
                    HomeScreenApp(bundleID: "com.tencent.xin", displayName: "WeChat"),
                    HomeScreenApp(bundleID: "com.apple.Music", displayName: "Music")
                ])
            ],
            summaryText: "Group apps with adversarial duplicates"
        )

        let groupReceipt = try await repository.applyPlan(groupPlan)
        XCTAssertTrue(groupReceipt.syncedDesiredIconState)
        XCTAssertEqual(groupReceipt.widgetCount, 2)

        let afterGroupDict = try env.readPlistDictionary(at: iconURL)
        XCTAssertEqual(IconLayoutEngine.allAppMultiset(in: afterGroupDict), initialMultiset)
        XCTAssertEqual(afterGroupDict["buttonBar"] as? [String], dock)
        XCTAssertEqual(afterGroupDict["metadataVersion"] as? Int, 3)
        XCTAssertEqual(try Data(contentsOf: iconURL), try Data(contentsOf: desiredURL))

        // Verify Smart Stack widget survived intact (not dissolved into loose apps).
        let afterGroupLists = try XCTUnwrap(afterGroupDict["iconLists"] as? [[Any]])
        XCTAssertEqual(IconLayoutEngine.widgetCount(in: afterGroupLists), 2)

        // Verify Osmium journal and version records were persisted and finalized.
        let journal = try await env.journalStore.journal(id: groupReceipt.transactionID)
        XCTAssertEqual(journal?.phase, .completed)
        let versions = try await env.versionStore.versions(for: AppearanceAssetIDs.springBoardLayout)
        XCTAssertGreaterThanOrEqual(versions.count, 2)
        XCTAssertTrue(versions.contains { $0.pinned })

        // Now run Sort Z -> A and Dissolve, verifying multiset conservation at every step.
        let sortPlan = try await repository.buildQuickPlan(.sort, descending: true, selectedPages: [0])
        _ = try await repository.applyPlan(sortPlan)
        let afterSortDict = try env.readPlistDictionary(at: iconURL)
        XCTAssertEqual(IconLayoutEngine.allAppMultiset(in: afterSortDict), initialMultiset)

        let dissolvePlan = try await repository.buildQuickPlan(.dissolve, descending: false, selectedPages: [0])
        _ = try await repository.applyPlan(dissolvePlan)
        let afterDissolveDict = try env.readPlistDictionary(at: iconURL)
        XCTAssertEqual(IconLayoutEngine.allAppMultiset(in: afterDissolveDict), initialMultiset)
    }

    func testIconMultisetViolationAbortsWithoutMutatingDisk() async throws {
        let pages: [[Any]] = [
            ["com.apple.camera", "com.apple.Music", "com.apple.weather"]
        ]
        let (origBytes, _) = try env.writeIconState(pages: pages, includeDesired: false)
        let iconURL = env.springBoardDir.appendingPathComponent("IconState.plist")
        let origHash = TextDiffEngine.sha256Hex(origBytes)

        let repository = LayoutRepository(
            authorizer: env.authorizer,
            storageDirectory: env.layoutStorageDir,
            persistence: env.persistence
        )

        // Candidate drops com.apple.weather and duplicates com.apple.camera.
        let brokenDict: [String: Any] = [
            "buttonBar": ["com.apple.mobilephone", "com.apple.mobilesafari"],
            "iconLists": [["com.apple.camera", "com.apple.camera", "com.apple.Music"]]
        ]
        let brokenData = try PropertyListSerialization.data(fromPropertyList: brokenDict, format: .binary, options: 0)

        do {
            _ = try await repository.applyValidatedLayoutData(brokenData)
            XCTFail("Expected iconMultisetMismatch error")
        } catch let error as AppearanceError {
            guard case .iconMultisetMismatch(let missing, let extra) = error else {
                XCTFail("Unexpected AppearanceError: \(error)")
                return
            }
            XCTAssertEqual(missing["com.apple.weather"], 1)
            XCTAssertEqual(extra["com.apple.camera"], 1)
        }

        // Disk file and journal store must remain completely untouched.
        let diskBytes = try Data(contentsOf: iconURL)
        XCTAssertEqual(TextDiffEngine.sha256Hex(diskBytes), origHash)
        let journals = try await env.journalStore.allJournals()
        XCTAssertTrue(journals.isEmpty)
    }

    func testPreviewPlanDoesNotMutateDiskOrCreateJournals() async throws {
        let pages: [[Any]] = [
            ["com.apple.weather", "com.apple.camera", "com.apple.Music"]
        ]
        let (origBytes, _) = try env.writeIconState(pages: pages)
        let iconURL = env.springBoardDir.appendingPathComponent("IconState.plist")

        let repository = LayoutRepository(
            authorizer: env.authorizer,
            storageDirectory: env.layoutStorageDir,
            persistence: env.persistence
        )

        let plan = try await repository.buildQuickPlan(.sort, descending: false, selectedPages: [0])
        let preview = try await repository.previewPlan(plan)
        XCTAssertEqual(preview.count, 1)
        XCTAssertEqual(preview[0].looseApps.count, 3)

        // Generating a preview must never write disk, create versions, or create journals.
        XCTAssertEqual(try Data(contentsOf: iconURL), origBytes)
        let journals = try await env.journalStore.allJournals()
        let versions = try await env.versionStore.allVersions()
        XCTAssertTrue(journals.isEmpty)
        XCTAssertTrue(versions.isEmpty)
    }

    func testSaveAndRestoreSnapshotAndDesiredSyncRollback() async throws {
        let pages: [[Any]] = [
            ["com.apple.weather", "com.apple.camera", "com.apple.Music"]
        ]
        let (origBytes, origDesired) = try env.writeIconState(pages: pages, includeDesired: true)
        let iconURL = env.springBoardDir.appendingPathComponent("IconState.plist")
        let desiredURL = env.springBoardDir.appendingPathComponent("DesiredIconState.plist")

        let repository = LayoutRepository(
            authorizer: env.authorizer,
            storageDirectory: env.layoutStorageDir,
            persistence: env.persistence
        )

        let snapshot = try await repository.saveSnapshot(name: "Before Sort")
        let sortPlan = try await repository.buildQuickPlan(.sort, descending: true, selectedPages: [0])
        let applyReceipt = try await repository.applyPlan(sortPlan)
        XCTAssertNotEqual(try Data(contentsOf: iconURL), origBytes)
        XCTAssertEqual(applyReceipt.verifiedIconStateSHA256, TextDiffEngine.sha256Hex(try Data(contentsOf: iconURL)))

        // Restore named snapshot -> disk matches exact original bytes.
        _ = try await repository.restoreSnapshot(snapshot.id)
        XCTAssertEqual(try Data(contentsOf: iconURL), origBytes)
        XCTAssertEqual(try Data(contentsOf: desiredURL), origDesired)

        // Inject failure while syncing DesiredIconState.plist -> primary IconState.plist must roll back cleanly.
        let faultyRepo = LayoutRepository(
            authorizer: env.authorizer,
            storageDirectory: env.layoutStorageDir,
            persistence: env.persistence,
            beforeWriteHook: { fileName in
                if fileName == "DesiredIconState.plist" {
                    throw AppearanceError.ioFailed("Simulated DesiredIconState write failure")
                }
            }
        )
        do {
            _ = try await faultyRepo.applyPlan(sortPlan)
            XCTFail("Expected simulated DesiredIconState failure")
        } catch {
            // Expected
        }
        XCTAssertEqual(try Data(contentsOf: iconURL), origBytes)
        XCTAssertEqual(try Data(contentsOf: desiredURL), origDesired)
    }
}
