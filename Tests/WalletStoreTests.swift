// SPDX-License-Identifier: GPL-3.0-only
//
// WalletStoreTests.swift
// Simulator XCTest suite exercising real /Passes/Cards/*.pkpass + .cache/.pkcache
// layouts, multi-card enumeration, per-card transactions, batch-then-single restore,
// missing/empty/regenerated caches, interruption recovery, and mismatch guards.

import Foundation
import UIKit
import XCTest
@testable import Osmium

// MARK: - Fault-Injecting Wallet File Access Adapter

private actor FaultInjectingWalletFileAccess: WalletFileAccessAdapter {
    private let base = LocalWalletFileAccessAdapter()

    private var failWriteFileNames: Set<String> = []
    private var tamperRereadFileNames: Set<String> = []

    func failNextWrite(matchingLastPathComponent name: String) {
        failWriteFileNames.insert(name)
    }

    func tamperNextReread(matchingLastPathComponent name: String) {
        tamperRereadFileNames.insert(name)
    }

    func listDirectoryNames(at directoryURL: URL, within rootURL: URL) async throws -> [String] {
        try await base.listDirectoryNames(at: directoryURL, within: rootURL)
    }

    func statItem(at url: URL, within rootURL: URL) async throws -> WalletFileStat {
        try await base.statItem(at: url, within: rootURL)
    }

    func readRegularFile(at url: URL, within rootURL: URL) async throws -> Data? {
        try await base.readRegularFile(at: url, within: rootURL)
    }

    func readRegularFile(at url: URL, within rootURL: URL, maxBytes: Int) async throws -> Data? {
        try await base.readRegularFile(at: url, within: rootURL, maxBytes: maxBytes)
    }

    func rereadRegularFileUncached(at url: URL, within rootURL: URL) async throws -> Data? {
        let name = url.lastPathComponent
        if tamperRereadFileNames.remove(name) != nil {
            return Data("TAMPERED_REREAD_BYTES".utf8)
        }
        return try await base.rereadRegularFileUncached(at: url, within: rootURL)
    }

    func writeRegularFileAtomically(
        data: Data,
        to url: URL,
        within rootURL: URL,
        permissions: UInt16?
    ) async throws {
        let name = url.lastPathComponent
        if failWriteFileNames.remove(name) != nil {
            throw WalletError.ioFailed("Injected write failure for \(name)")
        }
        try await base.writeRegularFileAtomically(
            data: data,
            to: url,
            within: rootURL,
            permissions: permissions
        )
    }

    func removeRegularFileIfPresent(at url: URL, within rootURL: URL) async throws {
        try await base.removeRegularFileIfPresent(at: url, within: rootURL)
    }
}

// MARK: - Test Suite

final class WalletStoreTests: XCTestCase {
    private var tempRoot: URL!
    private var passesRoot: URL!
    private var cardsRoot: URL!
    private var storagePaths: StoragePaths!
    private var blobStore: JSONBlobStore!
    private var versionStore: JSONVersionStore!
    private var taskStore: JSONTaskStore!
    private var p0JournalStore: JSONJournalStore!
    private var coordinator: TaskCoordinator!
    private var backupStore: JSONWalletBackupStore!
    private var walletJournalStore: JSONWalletJournalStore!
    private var cardStateStore: JSONWalletCardStateStore!
    private var faultFileAccess: FaultInjectingWalletFileAccess!
    private var store: WalletStore!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("OsmiumWalletTests-\(UUID().uuidString)", isDirectory: true)
        let passes = root.appendingPathComponent("Passes", isDirectory: true)
        let cards = passes.appendingPathComponent("Cards", isDirectory: true)
        let appSupport = root.appendingPathComponent("AppSupport", isDirectory: true)
        try FileManager.default.createDirectory(at: cards, withIntermediateDirectories: true)

        let paths = StoragePaths(rootDirectory: appSupport)
        try paths.ensureDirectoriesExist()

        let blobs = JSONBlobStore(paths: paths)
        let versions = JSONVersionStore(paths: paths)
        let tasks = JSONTaskStore(paths: paths)
        let p0Journals = JSONJournalStore(paths: paths)
        let coord = TaskCoordinator(taskStore: tasks)
        let wBackups = JSONWalletBackupStore(paths: paths)
        let wJournals = JSONWalletJournalStore(paths: paths)
        let wStates = JSONWalletCardStateStore(paths: paths)
        let faultFS = FaultInjectingWalletFileAccess()

        let rootAccess = DirectoryWalletPassesRootAccess(
            authorizedRootURL: passes,
            origin: .authorizedFixtureRoot(label: "xctest-wallet"),
            deviceID: "test-device-01"
        )

        self.tempRoot = root
        self.passesRoot = passes
        self.cardsRoot = cards
        self.storagePaths = paths
        self.blobStore = blobs
        self.versionStore = versions
        self.taskStore = tasks
        self.p0JournalStore = p0Journals
        self.coordinator = coord
        self.backupStore = wBackups
        self.walletJournalStore = wJournals
        self.cardStateStore = wStates
        self.faultFileAccess = faultFS
        self.store = WalletStore(
            rootAccess: rootAccess,
            fileAccess: faultFS,
            codec: CoreGraphicsWalletArtworkCodec(),
            blobStore: blobs,
            versionStore: versions,
            taskStore: tasks,
            coordinator: coord,
            backupStore: wBackups,
            journalStore: wJournals,
            cardStateStore: wStates
        )
    }

    override func tearDownWithError() throws {
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        store = nil
        try super.tearDownWithError()
    }

    // MARK: - 1. Multi-Card Enumeration, Capability Honesty & Corrupt Pass Isolation

    func testMultiCardEnumerationHonestCapabilityAndIssueIsolation() async throws {
        // Empty root reports noCardsInstalled and never claims real device support.
        let emptyCap = await store.probeCapability()
        XCTAssertEqual(emptyCap, .unavailable(reason: .noCardsInstalled))
        XCTAssertFalse(emptyCap.canClaimRealDeviceSupport)

        // Card 1: Multi-scale PNG bank card with both .cache and .pkcache.
        try createPassFixture(
            cardID: "card-bank-01",
            organization: "Acme Bank",
            logoText: "Acme Sapphire",
            passTypeIdentifier: "paymentpass.com.acme",
            serialNumber: "SN-BANK-001",
            network: "Visa",
            artworks: [
                ("cardBackgroundCombined@3x.png", makeSolidPNG(width: 1536, height: 969, color: .systemBlue)),
                ("cardBackgroundCombined@2x.png", makeSolidPNG(width: 1024, height: 646, color: .systemBlue)),
                ("cardBackgroundCombined.png", makeSolidPNG(width: 512, height: 323, color: .systemBlue))
            ],
            caches: [
                .cache: ["FrontFace": Data("orig-cache-front".utf8), "Preview": Data("orig-cache-prev".utf8)],
                .pkcache: ["FrontFace": Data("orig-pkcache-front".utf8)]
            ]
        )

        // Card 2: PDF-only transit pass (like Octopus) with only .pkcache.
        try createPassFixture(
            cardID: "card-transit-pdf",
            organization: "Metro Transit",
            logoText: "Octopus Express",
            passTypeIdentifier: "paymentpass.com.transit",
            serialNumber: "SN-OCT-002",
            network: "Transit",
            artworks: [
                ("cardBackgroundCombined.pdf", makeSolidPDF(width: 1536, height: 969, color: .systemOrange))
            ],
            caches: [
                .pkcache: ["FrontFace": Data("orig-oct-front".utf8)]
            ]
        )

        // Card 3: Apple Card/Cash style pass with no static card artwork -> realtimeMetalOnly.
        try createPassFixture(
            cardID: "card-apple-cash",
            organization: "Apple",
            logoText: "Apple Cash",
            passTypeIdentifier: "paymentpass.com.apple",
            serialNumber: "SN-APPLE-003",
            network: "Apple Pay",
            artworks: [],
            caches: [:]
        )

        // Card 4: Corrupted pass.json -> must be isolated into `issues` without breaking valid cards.
        let corruptDir = cardsRoot.appendingPathComponent("card-corrupt.pkpass", isDirectory: true)
        try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
        try Data("{not-json".utf8).write(to: corruptDir.appendingPathComponent("pass.json"))

        let scan = try await store.scanCards()
        XCTAssertEqual(scan.cards.count, 3)
        XCTAssertEqual(scan.issues.count, 1)
        XCTAssertEqual(scan.issues.first?.cardID, "card-corrupt")
        XCTAssertFalse(scan.capability.canClaimRealDeviceSupport)

        let bankCard = try XCTUnwrap(scan.cards.first { $0.id == "card-bank-01" })
        XCTAssertEqual(bankCard.displayName, "Acme Sapphire")
        XCTAssertEqual(bankCard.network, "Visa")
        XCTAssertEqual(bankCard.artworkResources.count, 3)
        XCTAssertEqual(bankCard.primaryArtworkFileName, "cardBackgroundCombined@3x.png")
        XCTAssertEqual(bankCard.artworkResources.first { $0.scale == .scale3x }?.dimensions, .standard3x)
        XCTAssertEqual(bankCard.artworkResources.first { $0.scale == .scale2x }?.dimensions, .standard2x)
        XCTAssertEqual(bankCard.artworkResources.first { $0.scale == .scale1x }?.dimensions, .standard1x)
        XCTAssertTrue(bankCard.replaceability.isReplaceable)

        let pdfCard = try XCTUnwrap(scan.cards.first { $0.id == "card-transit-pdf" })
        XCTAssertEqual(pdfCard.artworkResources.count, 1)
        XCTAssertEqual(pdfCard.artworkResources.first?.format, .pdf)
        XCTAssertEqual(pdfCard.artworkResources.first?.dimensions, .standard3x)

        let appleCard = try XCTUnwrap(scan.cards.first { $0.id == "card-apple-cash" })
        XCTAssertFalse(appleCard.replaceability.isReplaceable)
        if case .realtimeMetalOnly = appleCard.replaceability {
            // expected
        } else {
            XCTFail("Expected realtimeMetalOnly for Apple Cash without static artwork")
        }

        // Simulator must NEVER report verified real-device capability even if origin is `.systemPassesRoot`.
        let systemOriginAccess = DirectoryWalletPassesRootAccess(
            authorizedRootURL: passesRoot,
            origin: .systemPassesRoot(backend: "simulated-hotd0g"),
            deviceID: "sim-device"
        )
        let simStore = WalletStore(
            paths: storagePaths,
            rootAccess: systemOriginAccess,
            blobStore: blobStore,
            versionStore: versionStore,
            taskStore: taskStore,
            coordinator: coordinator
        )
        let simCap = await simStore.probeCapability()
        XCTAssertFalse(simCap.canClaimRealDeviceSupport)
    }

    func testPrimaryArtworkThumbnailsBatchHonestAbsence() async throws {
        try createPassFixture(
            cardID: "card-thumb-png",
            organization: "Acme Bank",
            logoText: "Thumb PNG",
            passTypeIdentifier: "paymentpass.com.acme",
            serialNumber: "SN-THUMB-1",
            network: "Visa",
            artworks: [("cardBackgroundCombined@2x.png", makeSolidPNG(width: 1024, height: 646, color: .systemBlue))],
            caches: [:]
        )
        try createPassFixture(
            cardID: "card-thumb-none",
            organization: "Apple",
            logoText: "No Artwork",
            passTypeIdentifier: "paymentpass.com.apple",
            serialNumber: "SN-THUMB-2",
            network: "Apple Pay",
            artworks: [],
            caches: [:]
        )
        let scan = try await store.scanCards()
        let thumbs = await store.readPrimaryArtworkThumbnails(for: scan.cards, maxDimension: 256).thumbnails
        let png = try XCTUnwrap(thumbs["card-thumb-png"], "PNG card face thumbnail should render")
        let image = try XCTUnwrap(UIImage(data: png))
        XCTAssertLessThanOrEqual(max(image.size.width, image.size.height), 256)
        XCTAssertNil(thumbs["card-thumb-none"], "No-artwork card must be absent, never a fake face")

        // Face changed after scan: digest guard omits it instead of
        // showing a half-read or stale thumbnail.
        let faceURL = cardsRoot
            .appendingPathComponent("card-thumb-png.pkpass", isDirectory: true)
            .appendingPathComponent("cardBackgroundCombined@2x.png")
        try makeSolidPNG(width: 1024, height: 646, color: .systemRed).write(to: faceURL)
        let afterChange = await store.readPrimaryArtworkThumbnails(for: scan.cards, maxDimension: 256).thumbnails
        XCTAssertNil(afterChange["card-thumb-png"])

        // Through the existential the batch must dispatch to the real
        // store implementation, not the protocol default.
        let existential: any WalletStoreProtocol = store
        let rescan = try await store.scanCards()
        let viaExistential = await existential.readPrimaryArtworkThumbnails(
            for: rescan.cards, maxDimension: 256
        ).thumbnails
        XCTAssertNotNil(viaExistential["card-thumb-png"])
    }

    func testTailDigitsParsedOnlyWhenPublishedSuffix() async throws {
        try createPassFixture(
            cardID: "card-tail",
            organization: "Acme Bank",
            logoText: "Tail Card",
            passTypeIdentifier: "paymentpass.com.acme",
            serialNumber: "SN-TAIL-1",
            network: "Visa",
            artworks: [],
            caches: [:]
        )
        // Rewrite pass.json with a published suffix, plus a second
        // card whose suffix field is over-long (must be rejected).
        for (cardID, suffix) in [("card-tail", "1234")] {
            let url = cardsRoot.appendingPathComponent("\(cardID).pkpass/pass.json")
            var json = try XCTUnwrap(
                JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any]
            )
            json["paymentInformation"] = ["network": "Visa", "primaryAccountNumberSuffix": suffix]
            try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: url)
        }
        try createPassFixture(
            cardID: "card-tail-long",
            organization: "Acme Bank",
            logoText: "Tail Card",
            passTypeIdentifier: "paymentpass.com.acme",
            serialNumber: "SN-TAIL-2",
            network: "Visa",
            artworks: [],
            caches: [:]
        )
        let longURL = cardsRoot.appendingPathComponent("card-tail-long.pkpass/pass.json")
        var longJSON = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(contentsOf: longURL)) as? [String: Any]
        )
        longJSON["paymentInformation"] = ["network": "Visa", "primaryAccountNumberSuffix": "1234567890123456"]
        try JSONSerialization.data(withJSONObject: longJSON, options: [.sortedKeys]).write(to: longURL)

        let scan = try await store.scanCards()
        XCTAssertEqual(scan.cards.first { $0.id == "card-tail" }?.tailDigits, "1234")
        XCTAssertNil(scan.cards.first { $0.id == "card-tail-long" }?.tailDigits,
                     "Over-long suffix must never be exposed")
        XCTAssertNotNil(scan.cards.first { $0.id == "card-tail" }?.directoryModifiedAt)
    }

    /// Stage 15: long digit runs in pass-derived display text are
    /// redacted; short runs (dates, tail digits) survive.
    func testRedactLongDigitRuns() {
        XCTAssertEqual(
            WalletStore.redactLongDigitRuns("Card 1234 5678 9012 3456 end"),
            "Card \u{2022}\u{2022}\u{2022}\u{2022} end")
        XCTAssertEqual(WalletStore.redactLongDigitRuns("Tail 1234"), "Tail 1234")
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns("4111x1111x1111x1111").contains("4111"))
        XCTAssertFalse(WalletStore.redactLongDigitRuns("2026-12-26").contains("2026"))
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns("1234567890123456").contains("1234"))
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns("4111xx1111xx1111xx1111").contains("4111"))
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns("4111 x 1111 x 1111").contains("4111"))
        XCTAssertEqual(
            WalletStore.redactLongDigitRuns("Bank 1234567, branch"),
            "Bank \u{2022}\u{2022}\u{2022}\u{2022}, branch")
        // Wide separators cannot smuggle a full number (stage 20).
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns(
                "4111     1111     1111     1111").contains("4111"))
        XCTAssertFalse(
            WalletStore.redactLongDigitRuns(
                "4111 - - 1111 - - 1111").contains("4111"))
    }

    // MARK: - 2. Single-Card Replacement (PNG scales + PDF + pass.json untouched + journal coexistence)

    func testSingleCardReplacementPreservesDimensionsAndLeavesPassMetadataUntouched() async throws {
        let orig3x = makeSolidPNG(width: 1536, height: 969, color: .systemBlue)
        let orig2x = makeSolidPNG(width: 1024, height: 646, color: .systemBlue)
        let orig1x = makeSolidPNG(width: 512, height: 323, color: .systemBlue)
        let origPDF = makeSolidPDF(width: 1536, height: 969, color: .systemTeal)

        try createPassFixture(
            cardID: "card-png-pdf",
            organization: "Global Bank",
            logoText: "Platinum",
            passTypeIdentifier: "paymentpass.com.global",
            serialNumber: "SN-PLAT-01",
            network: "Mastercard",
            artworks: [
                ("cardBackgroundCombined@3x.png", orig3x),
                ("cardBackgroundCombined@2x.png", orig2x),
                ("cardBackgroundCombined.png", orig1x),
                ("cardBackgroundCombined.pdf", origPDF)
            ],
            caches: [
                .pkcache: ["FrontFace": Data("orig-front".utf8), "Preview": Data("orig-preview".utf8)]
            ]
        )

        let passDir = cardsRoot.appendingPathComponent("card-png-pdf.pkpass", isDirectory: true)
        let passJSONBefore = try Data(contentsOf: passDir.appendingPathComponent("pass.json"))
        let manifestBefore = try Data(contentsOf: passDir.appendingPathComponent("manifest.json"))
        let sigBefore = try Data(contentsOf: passDir.appendingPathComponent("signature"))
        let iconBefore = try Data(contentsOf: passDir.appendingPathComponent("icon@3x.png"))

        let card = try await store.readCard(cardID: "card-png-pdf")
        let replacementSource = makeSolidPNG(width: 1600, height: 1000, color: .systemPurple)

        let receipt = try await store.replaceCardArtwork(
            WalletReplaceRequest(
                expectedCard: card,
                sourceImageData: replacementSource,
                note: "Purple replacement"
            )
        )

        XCTAssertFalse(receipt.isRealDevicePassesRoot)
        XCTAssertEqual(receipt.displayRefreshState, .writtenAwaitingWalletReopen)
        XCTAssertEqual(receipt.writtenArtworkFiles.count, 4)
        XCTAssertEqual(receipt.invalidatedCacheFiles.count, 3) // FrontFace, Preview, PlaceHolder inside .pkcache
        XCTAssertEqual(receipt.missingCacheTargets.count, 3)   // .cache directory did not exist

        // Verify .cache directory was NOT created.
        XCTAssertFalse(FileManager.default.fileExists(atPath: cardsRoot.appendingPathComponent("card-png-pdf.cache").path))

        // Verify exact decoded dimensions for every scale + PDF on disk.
        let codec = CoreGraphicsWalletArtworkCodec()
        let after3x = try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png"))
        let after2x = try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png"))
        let after1x = try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined.png"))
        let afterPDF = try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined.pdf"))

        XCTAssertNotEqual(after3x, orig3x)
        XCTAssertNotEqual(afterPDF, origPDF)
        XCTAssertEqual(try codec.inspectDimensions(data: after3x, format: .png), .standard3x)
        XCTAssertEqual(try codec.inspectDimensions(data: after2x, format: .png), .standard2x)
        XCTAssertEqual(try codec.inspectDimensions(data: after1x, format: .png), .standard1x)
        XCTAssertEqual(try codec.inspectDimensions(data: afterPDF, format: .pdf), .standard3x)

        // Verify immutable pass metadata files were NEVER touched.
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("pass.json")), passJSONBefore)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("manifest.json")), manifestBefore)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("signature")), sigBefore)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("icon@3x.png")), iconBefore)

        // Verify pinned original backup exists and global VersionStore + JSONJournalStore coexist cleanly.
        let originalBackup = try await store.originalBackup(forCardID: "card-png-pdf")
        XCTAssertEqual(originalBackup?.versionID, receipt.backupVersionID)
        XCTAssertEqual(originalBackup?.pinnedOriginal, true)

        let globalVersions = try await versionStore.versions(for: card.asset.id)
        XCTAssertEqual(globalVersions.count, 2) // preWriteBackup (pinned) + postWriteCommit
        XCTAssertTrue(globalVersions.contains { $0.id == receipt.backupVersionID && $0.pinned })

        // Single-file JSONJournalStore must ignore `journal/wallet/` without decoding errors.
        let p0Journals = try await p0JournalStore.allJournals()
        XCTAssertTrue(p0Journals.isEmpty)
    }

    // MARK: - 3. Batch Replacement Followed by Single-Card Restore (Other Card Unchanged)

    func testBatchReplaceThenRestoreSingleCardLeavesOtherCardUnchanged() async throws {
        let cardAOrig3x = makeSolidPNG(width: 1536, height: 969, color: .systemRed)
        let cardAOrig2x = makeSolidPNG(width: 1024, height: 646, color: .systemRed)
        let cardAOrigCache = Data("card-a-original-cache".utf8)

        let cardBOrig3x = makeSolidPNG(width: 1536, height: 969, color: .systemGreen)
        let cardBOrig2x = makeSolidPNG(width: 1024, height: 646, color: .systemGreen)
        let cardBOrigCache = Data("card-b-original-cache".utf8)

        try createPassFixture(
            cardID: "card-alpha",
            organization: "Bank A",
            logoText: "Alpha",
            passTypeIdentifier: "paymentpass.com.alpha",
            serialNumber: "SN-A",
            network: "Visa",
            artworks: [
                ("cardBackgroundCombined@3x.png", cardAOrig3x),
                ("cardBackgroundCombined@2x.png", cardAOrig2x)
            ],
            caches: [
                .pkcache: ["FrontFace": cardAOrigCache]
            ]
        )
        try createPassFixture(
            cardID: "card-beta",
            organization: "Bank B",
            logoText: "Beta",
            passTypeIdentifier: "paymentpass.com.beta",
            serialNumber: "SN-B",
            network: "Mastercard",
            artworks: [
                ("cardBackgroundCombined@3x.png", cardBOrig3x),
                ("cardBackgroundCombined@2x.png", cardBOrig2x)
            ],
            caches: [
                .pkcache: ["FrontFace": cardBOrigCache]
            ]
        )

        let cardA = try await store.readCard(cardID: "card-alpha")
        let cardB = try await store.readCard(cardID: "card-beta")
        let batchImage = makeSolidPNG(width: 1536, height: 969, color: .systemIndigo)

        let batchReport = try await store.replaceCardsBatch(
            [
                WalletReplaceRequest(expectedCard: cardA, sourceImageData: batchImage, note: "Batch design"),
                WalletReplaceRequest(expectedCard: cardB, sourceImageData: batchImage, note: "Batch design")
            ],
            stopOnFailure: true
        )
        XCTAssertEqual(batchReport.succeededReceipts.count, 2)
        XCTAssertFalse(batchReport.stoppedEarlyOnFailure)

        // Capture Card B's batch-replaced bytes before restoring Card A.
        let cardBDir = cardsRoot.appendingPathComponent("card-beta.pkpass", isDirectory: true)
        let cardBBatch3x = try Data(contentsOf: cardBDir.appendingPathComponent("cardBackgroundCombined@3x.png"))
        let cardBBatch2x = try Data(contentsOf: cardBDir.appendingPathComponent("cardBackgroundCombined@2x.png"))
        let cardBBatchCache = try Data(contentsOf: cardsRoot.appendingPathComponent("card-beta.pkcache/FrontFace"))
        XCTAssertNotEqual(cardBBatch3x, cardBOrig3x)
        XCTAssertEqual(cardBBatchCache, WalletCacheConstants.invalidationMarkerData)

        // Restore ONLY Card A back to original.
        let cardAAfterBatch = try await store.readCard(cardID: "card-alpha")
        let restoreReceipt = try await store.restoreOriginalCard(
            expectedCard: cardAAfterBatch,
            cacheConflictPolicy: .requireReviewOnRegeneratedCache
        )
        XCTAssertEqual(restoreReceipt.cardID, "card-alpha")

        // Verify Card A is byte-for-byte back to original (artwork + cache).
        let cardADir = cardsRoot.appendingPathComponent("card-alpha.pkpass", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: cardADir.appendingPathComponent("cardBackgroundCombined@3x.png")), cardAOrig3x)
        XCTAssertEqual(try Data(contentsOf: cardADir.appendingPathComponent("cardBackgroundCombined@2x.png")), cardAOrig2x)
        XCTAssertEqual(try Data(contentsOf: cardsRoot.appendingPathComponent("card-alpha.pkcache/FrontFace")), cardAOrigCache)

        // Verify Card B is completely untouched and still holds batch-replaced artwork & cache!
        XCTAssertEqual(try Data(contentsOf: cardBDir.appendingPathComponent("cardBackgroundCombined@3x.png")), cardBBatch3x)
        XCTAssertEqual(try Data(contentsOf: cardBDir.appendingPathComponent("cardBackgroundCombined@2x.png")), cardBBatch2x)
        XCTAssertEqual(try Data(contentsOf: cardsRoot.appendingPathComponent("card-beta.pkcache/FrontFace")), cardBBatchCache)
    }

    // MARK: - 4. Missing Cache Directory, Absent Leaf vs 0-Byte Empty Cache File

    func testMissingCacheDirectoryAbsentLeafAndEmptyZeroByteCacheDistinction() async throws {
        let orig3x = makeSolidPNG(width: 1536, height: 969, color: .systemCyan)
        let origFront = Data("non-empty-front".utf8)
        let origEmpty = Data() // Intentional 0-byte empty regular file!

        // .cache exists with: FrontFace (non-empty), Preview (ABSENT), PlaceHolder (0-byte empty).
        // .pkcache directory does NOT exist at all.
        try createPassFixture(
            cardID: "card-cache-edge",
            organization: "Edge Bank",
            logoText: "Edge",
            passTypeIdentifier: "paymentpass.com.edge",
            serialNumber: "SN-EDGE-01",
            network: "Visa",
            artworks: [("cardBackgroundCombined@3x.png", orig3x)],
            caches: [
                .cache: [
                    "FrontFace": origFront,
                    "PlaceHolder": origEmpty
                ]
            ]
        )

        let card = try await store.readCard(cardID: "card-cache-edge")
        let previewBefore = try XCTUnwrap(card.cacheResources.first { $0.target == WalletCacheTarget(directoryKind: .cache, leaf: .preview) })
        let placeholderBefore = try XCTUnwrap(card.cacheResources.first { $0.target == WalletCacheTarget(directoryKind: .cache, leaf: .placeHolder) })
        XCTAssertTrue(previewBefore.directoryExisted)
        XCTAssertFalse(previewBefore.fileExisted)
        XCTAssertNil(previewBefore.sha256)

        XCTAssertTrue(placeholderBefore.directoryExisted)
        XCTAssertTrue(placeholderBefore.fileExisted)
        XCTAssertEqual(placeholderBefore.bytes, 0)
        XCTAssertEqual(placeholderBefore.sha256, WalletCacheConstants.emptyFileSHA256)

        // Replace card artwork.
        let receipt = try await store.replaceCardArtwork(
            WalletReplaceRequest(
                expectedCard: card,
                sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemPink)
            )
        )
        XCTAssertEqual(receipt.missingCacheTargets.count, 3) // all 3 leaves of absent .pkcache
        XCTAssertFalse(FileManager.default.fileExists(atPath: cardsRoot.appendingPathComponent("card-cache-edge.pkcache").path))

        // During replacement, invalidation created .cache/Preview and overwrote .cache/PlaceHolder.
        let cacheDir = cardsRoot.appendingPathComponent("card-cache-edge.cache", isDirectory: true)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("Preview")), WalletCacheConstants.invalidationMarkerData)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("PlaceHolder")), WalletCacheConstants.invalidationMarkerData)

        // Restore original card.
        let refreshed = try await store.readCard(cardID: "card-cache-edge")
        _ = try await store.restoreOriginalCard(
            expectedCard: refreshed,
            cacheConflictPolicy: .requireReviewOnRegeneratedCache
        )

        // FrontFace restored, Preview REMOVED (was absent), PlaceHolder restored as existing 0-byte empty file!
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("FrontFace")), origFront)
        XCTAssertFalse(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("Preview").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: cacheDir.appendingPathComponent("PlaceHolder").path))
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("PlaceHolder")), Data())
        XCTAssertFalse(FileManager.default.fileExists(atPath: cardsRoot.appendingPathComponent("card-cache-edge.pkcache").path))
    }

    // MARK: - 5. Cache Regeneration Detection & Review Policy

    func testCacheRegenerationDetectionReviewPolicyAndRestore() async throws {
        let orig3x = makeSolidPNG(width: 1536, height: 969, color: .systemBlue)
        let origCache = Data("original-frontface-cache".utf8)

        try createPassFixture(
            cardID: "card-regen",
            organization: "Regen Bank",
            logoText: "Regen",
            passTypeIdentifier: "paymentpass.com.regen",
            serialNumber: "SN-REGEN-01",
            network: "Visa",
            artworks: [("cardBackgroundCombined@3x.png", orig3x)],
            caches: [.pkcache: ["FrontFace": origCache]]
        )

        let card = try await store.readCard(cardID: "card-regen")
        _ = try await store.replaceCardArtwork(
            WalletReplaceRequest(
                expectedCard: card,
                sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemYellow)
            )
        )

        // Simulate iOS passd regenerating FrontFace after user opened Wallet.
        let regeneratedBytes = Data("passd-regenerated-frontface-v2".utf8)
        let frontFaceURL = cardsRoot.appendingPathComponent("card-regen.pkcache/FrontFace")
        try regeneratedBytes.write(to: frontFaceURL, options: .atomic)

        let updatedCard = try await store.readCard(cardID: "card-regen")
        let inspection = try await store.inspectCacheRegeneration(for: updatedCard)
        XCTAssertTrue(inspection.hasRegeneratedCaches)
        XCTAssertEqual(inspection.displayRefreshState, .cacheRegenerated)
        XCTAssertEqual(inspection.regeneratedEntries.map(\.target.canonicalKey), [".pkcache|FrontFace"])

        // Default `.requireReviewOnRegeneratedCache` must refuse silent overwrite.
        do {
            _ = try await store.restoreOriginalCard(
                expectedCard: updatedCard,
                cacheConflictPolicy: .requireReviewOnRegeneratedCache
            )
            XCTFail("Expected regeneratedCacheRequiresReview error")
        } catch let error as WalletError {
            guard case .regeneratedCacheRequiresReview(let errCardID, let entries) = error else {
                XCTFail("Unexpected WalletError: \(error)")
                return
            }
            XCTAssertEqual(errCardID, "card-regen")
            XCTAssertEqual(entries.count, 1)
            XCTAssertEqual(entries.first?.target.canonicalKey, ".pkcache|FrontFace")
        }

        // Regenerated cache still intact on disk until reviewed.
        XCTAssertEqual(try Data(contentsOf: frontFaceURL), regeneratedBytes)

        // After review, `.backupAndRestoreOriginal` backs up the regenerated cache and restores original!
        let restoreReceipt = try await store.restoreOriginalCard(
            expectedCard: updatedCard,
            cacheConflictPolicy: .backupAndRestoreOriginal
        )
        XCTAssertEqual(restoreReceipt.regeneratedCachesDetected.count, 1)
        XCTAssertEqual(try Data(contentsOf: frontFaceURL), origCache)

        // Confirm pre-restore backup preserved the regenerated cache bytes in BlobStore.
        let preRestoreBackup = try await backupStore.manifest(
            cardID: "card-regen", versionID: restoreReceipt.preRestoreBackupVersionID
        )
        let preRestoreManifest = try XCTUnwrap(preRestoreBackup)
        let savedRegenEntry = try XCTUnwrap(preRestoreManifest.cacheEntries.first { $0.target == ".pkcache|FrontFace" })
        let savedRegenBlob = try await blobStore.read(digest: try XCTUnwrap(savedRegenEntry.storage))
        XCTAssertEqual(savedRegenBlob, regeneratedBytes)
    }

    // MARK: - 6. In-Process Fault Injection & Verified Reverse Rollback

    func testFaultInjectionDuringArtworkCacheAndRereadRollsBackCleanly() async throws {
        let orig3x = makeSolidPNG(width: 1536, height: 969, color: .systemBlue)
        let orig2x = makeSolidPNG(width: 1024, height: 646, color: .systemBlue)
        let origFront = Data("safe-front-cache".utf8)
        let origPreview = Data("safe-preview-cache".utf8)

        try createPassFixture(
            cardID: "card-fault",
            organization: "Fault Bank",
            logoText: "FaultSafe",
            passTypeIdentifier: "paymentpass.com.fault",
            serialNumber: "SN-FAULT-01",
            network: "Visa",
            artworks: [
                ("cardBackgroundCombined@3x.png", orig3x),
                ("cardBackgroundCombined@2x.png", orig2x)
            ],
            caches: [
                .pkcache: ["FrontFace": origFront, "Preview": origPreview]
            ]
        )

        let passDir = cardsRoot.appendingPathComponent("card-fault.pkpass", isDirectory: true)
        let cacheDir = cardsRoot.appendingPathComponent("card-fault.pkcache", isDirectory: true)

        // Subcase A: Fail on second artwork file (@3x after @2x already written).
        let card1 = try await store.readCard(cardID: "card-fault")
        await faultFileAccess.failNextWrite(matchingLastPathComponent: "cardBackgroundCombined@3x.png")
        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: card1,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemRed)
                )
            )
            XCTFail("Expected write failure")
        } catch is WalletError {}

        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png")), orig2x)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), orig3x)

        // Subcase B: Fail during cache invalidation (Preview) after artwork & FrontFace were written.
        let card2 = try await store.readCard(cardID: "card-fault")
        await faultFileAccess.failNextWrite(matchingLastPathComponent: "Preview")
        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: card2,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemGreen)
                )
            )
            XCTFail("Expected cache write failure")
        } catch is WalletError {}

        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), orig3x)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png")), orig2x)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("FrontFace")), origFront)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("Preview")), origPreview)

        // Subcase C: Tamper independent reread after all writes -> triggers automatic verified rollback.
        let card3 = try await store.readCard(cardID: "card-fault")
        await faultFileAccess.tamperNextReread(matchingLastPathComponent: "cardBackgroundCombined@3x.png")
        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: card3,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemOrange)
                )
            )
            XCTFail("Expected rereadVerificationFailed")
        } catch let error as WalletError {
            guard case .rereadVerificationFailed(let target, _) = error else {
                XCTFail("Expected rereadVerificationFailed, got \(error)")
                return
            }
            XCTAssertEqual(target, "cardBackgroundCombined@3x.png")
        }

        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), orig3x)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png")), orig2x)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("FrontFace")), origFront)
        XCTAssertEqual(try Data(contentsOf: cacheDir.appendingPathComponent("Preview")), origPreview)
    }

    // MARK: - 7. Startup Crash Recovery (Partial Write, Verifying Auto-Complete & External Mod Block)

    func testStartupCrashRecoveryPartialWriteAutoCompleteAndExternalModification() async throws {
        let orig3x = makeSolidPNG(width: 1536, height: 969, color: .systemBlue)
        let orig2x = makeSolidPNG(width: 1024, height: 646, color: .systemBlue)
        let new3x = makeSolidPNG(width: 1536, height: 969, color: .systemMint)
        let new2x = makeSolidPNG(width: 1024, height: 646, color: .systemMint)
        let origCache = Data("crash-orig-cache".utf8)

        try createPassFixture(
            cardID: "card-crash",
            organization: "Crash Bank",
            logoText: "Resilient",
            passTypeIdentifier: "paymentpass.com.crash",
            serialNumber: "SN-CRASH-01",
            network: "Visa",
            artworks: [
                ("cardBackgroundCombined@3x.png", orig3x),
                ("cardBackgroundCombined@2x.png", orig2x)
            ],
            caches: [
                .pkcache: ["FrontFace": origCache]
            ]
        )

        let card = try await store.readCard(cardID: "card-crash")
        let passDir = cardsRoot.appendingPathComponent("card-crash.pkpass", isDirectory: true)
        let cacheURL = cardsRoot.appendingPathComponent("card-crash.pkcache/FrontFace")

        let orig3xBlob = try await blobStore.store(data: orig3x)
        let orig2xBlob = try await blobStore.store(data: orig2x)
        let new3xBlob = try await blobStore.store(data: new3x)
        let new2xBlob = try await blobStore.store(data: new2x)
        let origCacheBlob = try await blobStore.store(data: origCache)
        let invalidBlob = try await blobStore.store(data: WalletCacheConstants.invalidationMarkerData)

        let backupVersionID = UUID()
        let backupManifest = WalletBackupManifest(
            deviceRef: card.identity.deviceID,
            cardID: card.id,
            cardName: card.displayName,
            cardIdentity: card.identity,
            versionID: backupVersionID,
            direction: .preWriteBackup,
            baseDigest: card.baselineCompositeDigest,
            taskID: UUID(),
            pinnedOriginal: true,
            entries: [
                WalletBackupManifestEntry(
                    kind: .artwork,
                    target: "cardBackgroundCombined@3x.png",
                    existed: true,
                    storage: orig3xBlob.digest,
                    size: orig3xBlob.bytes,
                    sha256: orig3xBlob.digest,
                    metadata: WalletFileMetadata(format: .png, scale: .scale3x, dimensions: .standard3x)
                ),
                WalletBackupManifestEntry(
                    kind: .artwork,
                    target: "cardBackgroundCombined@2x.png",
                    existed: true,
                    storage: orig2xBlob.digest,
                    size: orig2xBlob.bytes,
                    sha256: orig2xBlob.digest,
                    metadata: WalletFileMetadata(format: .png, scale: .scale2x, dimensions: .standard2x)
                ),
                WalletBackupManifestEntry(
                    kind: .cache,
                    target: ".pkcache|FrontFace",
                    existed: true,
                    storage: origCacheBlob.digest,
                    size: origCacheBlob.bytes,
                    sha256: origCacheBlob.digest,
                    metadata: WalletFileMetadata(cacheDirectoryExisted: true)
                )
            ]
        )
        try await backupStore.saveManifest(backupManifest)

        let journalEntries: [WalletJournalEntryState] = [
            WalletJournalEntryState(
                kind: .artwork,
                target: "cardBackgroundCombined@3x.png",
                beforeDirectoryExisted: true,
                beforeExisted: true,
                beforeSHA256: orig3xBlob.digest,
                beforeBytes: orig3xBlob.bytes,
                beforePermissions: 0o644,
                afterExisted: true,
                afterSHA256: new3xBlob.digest,
                afterBytes: new3xBlob.bytes,
                expectedDimensions: .standard3x
            ),
            WalletJournalEntryState(
                kind: .artwork,
                target: "cardBackgroundCombined@2x.png",
                beforeDirectoryExisted: true,
                beforeExisted: true,
                beforeSHA256: orig2xBlob.digest,
                beforeBytes: orig2xBlob.bytes,
                beforePermissions: 0o644,
                afterExisted: true,
                afterSHA256: new2xBlob.digest,
                afterBytes: new2xBlob.bytes,
                expectedDimensions: .standard2x
            ),
            WalletJournalEntryState(
                kind: .cache,
                target: ".pkcache|FrontFace",
                beforeDirectoryExisted: true,
                beforeExisted: true,
                beforeSHA256: origCacheBlob.digest,
                beforeBytes: origCacheBlob.bytes,
                beforePermissions: 0o644,
                afterExisted: true,
                afterSHA256: invalidBlob.digest,
                afterBytes: invalidBlob.bytes,
                expectedDimensions: nil
            )
        ]

        // Scenario 1: Crash mid-write (artwork @3x updated, @2x & cache still original).
        try new3x.write(to: passDir.appendingPathComponent("cardBackgroundCombined@3x.png"), options: .atomic)
        let partialTxID = UUID()
        try await walletJournalStore.save(
            WalletTransactionJournal(
                id: partialTxID,
                taskID: UUID(),
                operationKind: .replaceArtwork,
                assetID: card.asset.id,
                cardIdentity: card.identity,
                phase: .writing,
                subStage: .writingArtwork,
                backupVersionID: backupVersionID,
                entries: journalEntries,
                writtenTargets: ["artwork:cardBackgroundCombined@3x.png"]
            )
        )

        let partialReport = try await store.scanAndRecoverInterruptedTransactions()
        XCTAssertEqual(partialReport.autoRolledBackIDs, [partialTxID])
        XCTAssertTrue(partialReport.blockedForManualResolution.isEmpty)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), orig3x)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png")), orig2x)
        XCTAssertEqual(try Data(contentsOf: cacheURL), origCache)

        // Scenario 2: Crash during `.verifying` when all writes already landed on disk -> auto-complete!
        try new3x.write(to: passDir.appendingPathComponent("cardBackgroundCombined@3x.png"), options: .atomic)
        try new2x.write(to: passDir.appendingPathComponent("cardBackgroundCombined@2x.png"), options: .atomic)
        try WalletCacheConstants.invalidationMarkerData.write(to: cacheURL, options: .atomic)
        let verifyingTxID = UUID()
        try await walletJournalStore.save(
            WalletTransactionJournal(
                id: verifyingTxID,
                taskID: UUID(),
                operationKind: .replaceArtwork,
                assetID: card.asset.id,
                cardIdentity: card.identity,
                phase: .verifying,
                subStage: .verifyingReread,
                backupVersionID: backupVersionID,
                entries: journalEntries
            )
        )

        let verifyReport = try await store.scanAndRecoverInterruptedTransactions()
        XCTAssertEqual(verifyReport.autoCompletedIDs, [verifyingTxID])
        let recoveredJournal = try await walletJournalStore.journal(id: verifyingTxID)
        XCTAssertEqual(recoveredJournal?.phase, .completed)

        // Scenario 3: Crash during `.writing` with external unknown artwork -> blocked for manual resolution!
        let externalArtwork = makeSolidPNG(width: 1536, height: 969, color: .systemBrown)
        try externalArtwork.write(to: passDir.appendingPathComponent("cardBackgroundCombined@3x.png"), options: .atomic)
        let blockedTxID = UUID()
        try await walletJournalStore.save(
            WalletTransactionJournal(
                id: blockedTxID,
                taskID: UUID(),
                operationKind: .replaceArtwork,
                assetID: card.asset.id,
                cardIdentity: card.identity,
                phase: .writing,
                subStage: .writingArtwork,
                backupVersionID: backupVersionID,
                entries: journalEntries
            )
        )

        let blockedReport = try await store.scanAndRecoverInterruptedTransactions()
        XCTAssertEqual(blockedReport.blockedForManualResolution.map(\.id), [blockedTxID])
        // Must not overwrite external artwork automatically.
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), externalArtwork)

        // Normal writes must be blocked while unresolved.
        let blockedCard = try await store.readCard(cardID: "card-crash")
        XCTAssertTrue(blockedCard.isBlockedForRecovery)
        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(expectedCard: blockedCard, sourceImageData: new3x)
            )
            XCTFail("Expected cardBlockedForRecovery")
        } catch let error as WalletError {
            guard case .cardBlockedForRecovery(let cid, let tx) = error else {
                XCTFail("Unexpected error: \(error)")
                return
            }
            XCTAssertEqual(cid, "card-crash")
            XCTAssertEqual(tx, blockedTxID)
        }

        // Manual resolution `.forceRestoreBackup` restores original bytes and unblocks card.
        let resolved = try await store.resolveBlockedTransaction(
            transactionID: blockedTxID,
            choice: .forceRestoreBackup
        )
        XCTAssertFalse(resolved.needsManualResolution)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@3x.png")), orig3x)
        XCTAssertEqual(try Data(contentsOf: passDir.appendingPathComponent("cardBackgroundCombined@2x.png")), orig2x)
        XCTAssertEqual(try Data(contentsOf: cacheURL), origCache)
    }

    // MARK: - 8. Card Mismatch Protection, Whitelist, Symlink Guard & Rolling Retention

    func testCardMismatchSymlinkWhitelistAndRollingBackupRetention() async throws {
        let origA = makeSolidPNG(width: 1536, height: 969, color: .systemBlue)
        let origB = makeSolidPNG(width: 1536, height: 969, color: .systemRed)

        try createPassFixture(
            cardID: "card-one",
            organization: "Bank One",
            logoText: "One",
            passTypeIdentifier: "paymentpass.com.one",
            serialNumber: "SN-ONE",
            network: "Visa",
            artworks: [("cardBackgroundCombined@3x.png", origA)],
            caches: [.pkcache: ["FrontFace": Data("one-cache".utf8)]]
        )
        try createPassFixture(
            cardID: "card-two",
            organization: "Bank Two",
            logoText: "Two",
            passTypeIdentifier: "paymentpass.com.two",
            serialNumber: "SN-TWO",
            network: "Mastercard",
            artworks: [("cardBackgroundCombined@3x.png", origB)],
            caches: [.pkcache: ["FrontFace": Data("two-cache".utf8)]]
        )

        let cardOne = try await store.readCard(cardID: "card-one")
        let cardTwo = try await store.readCard(cardID: "card-two")

        // Disallowed target filenames must be rejected.
        XCTAssertNil(WalletArtworkRules.classify(fileName: "pass.json"))
        XCTAssertNil(WalletArtworkRules.classify(fileName: "manifest.json"))
        XCTAssertNil(WalletArtworkRules.classify(fileName: "signature"))
        XCTAssertNil(WalletArtworkRules.classify(fileName: "icon@3x.png"))
        XCTAssertNil(WalletArtworkRules.classify(fileName: "../card-two.pkpass/cardBackgroundCombined@3x.png"))
        do {
            _ = try await store.readArtworkData(cardID: "card-one", fileName: "pass.json")
            XCTFail("Expected disallowedTargetPath")
        } catch let error as WalletError {
            guard case .disallowedTargetPath = error else {
                XCTFail("Expected disallowedTargetPath, got \(error)")
                return
            }
        }

        // Replace card-two to generate a real backup manifest for card-two.
        let cardTwoReceipt = try await store.replaceCardArtwork(
            WalletReplaceRequest(
                expectedCard: cardTwo,
                sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemPurple)
            )
        )

        // Forge / cross-wire a manifest belonging to card-two's identity under card-one's lookup:
        // must be blocked with `cardIdentityMismatch` without touching card-one!
        let cardTwoBackup = try await backupStore.manifest(
            cardID: "card-two", versionID: cardTwoReceipt.backupVersionID
        )
        let cardTwoManifest = try XCTUnwrap(cardTwoBackup)
        let mismatchedManifest = WalletBackupManifest(
            deviceRef: cardTwoManifest.deviceRef,
            cardID: "card-one",
            cardName: cardTwoManifest.cardName,
            cardIdentity: cardTwoManifest.cardIdentity, // mismatched cardIdentity!
            versionID: UUID(),
            direction: .preWriteBackup,
            baseDigest: cardTwoManifest.baseDigest,
            taskID: UUID(),
            pinnedOriginal: false,
            entries: cardTwoManifest.entries
        )
        try await backupStore.saveManifest(mismatchedManifest)

        do {
            _ = try await store.restoreCard(
                WalletRestoreRequest(
                    expectedCard: cardOne,
                    targetVersionID: mismatchedManifest.versionID
                )
            )
            XCTFail("Expected cardIdentityMismatch when restoring cross-card manifest")
        } catch let error as WalletError {
            guard case .cardIdentityMismatch = error else {
                XCTFail("Expected cardIdentityMismatch, got \(error)")
                return
            }
        }
        // Card One must remain untouched.
        XCTAssertEqual(
            try Data(contentsOf: cardsRoot.appendingPathComponent("card-one.pkpass/cardBackgroundCombined@3x.png")),
            origA
        )

        // Mutate pass.json (e.g. swapped card with different serialNumber) after scan -> blocked with cardIdentityMismatch!
        let cardOnePassJSON = cardsRoot.appendingPathComponent("card-one.pkpass/pass.json")
        let originalPassJSONBytes = try Data(contentsOf: cardOnePassJSON)
        let swappedJSON = try JSONSerialization.data(
            withJSONObject: [
                "organizationName": "Bank One",
                "logoText": "One",
                "passTypeIdentifier": "paymentpass.com.one",
                "serialNumber": "SN-SWAPPED-999"
            ]
        )
        try swappedJSON.write(to: cardOnePassJSON, options: .atomic)

        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: cardOne,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemTeal)
                )
            )
            XCTFail("Expected cardIdentityMismatch when pass.json changed")
        } catch let error as WalletError {
            guard case .cardIdentityMismatch = error else {
                XCTFail("Expected cardIdentityMismatch, got \(error)")
                return
            }
        }
        // Restore original pass.json for remaining checks.
        try originalPassJSONBytes.write(to: cardOnePassJSON, options: .atomic)

        // Inject symlink as cache file -> blocked with nonRegularFileDetected!
        let symlinkCacheURL = cardsRoot.appendingPathComponent("card-one.pkcache/Preview")
        let outsideFile = tempRoot.appendingPathComponent("secret.txt")
        try Data("do-not-touch".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: symlinkCacheURL, withDestinationURL: outsideFile)

        do {
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: cardOne,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: .systemYellow)
                )
            )
            XCTFail("Expected nonRegularFileDetected for symlink cache leaf")
        } catch let error as WalletError {
            guard case .nonRegularFileDetected = error else {
                XCTFail("Expected nonRegularFileDetected, got \(error)")
                return
            }
        }
        XCTAssertEqual(try Data(contentsOf: outsideFile), Data("do-not-touch".utf8))
        try FileManager.default.removeItem(at: symlinkCacheURL)

        // Rolling retention: perform 10 replacements and confirm pinned original is preserved + rolling <= 8.
        let colors: [UIColor] = [
            .systemRed, .systemOrange, .systemYellow, .systemGreen, .systemMint,
            .systemTeal, .systemCyan, .systemBlue, .systemIndigo, .systemPurple
        ]
        for (idx, color) in colors.enumerated() {
            let latest = try await store.readCard(cardID: "card-one")
            _ = try await store.replaceCardArtwork(
                WalletReplaceRequest(
                    expectedCard: latest,
                    sourceImageData: makeSolidPNG(width: 1536, height: 969, color: color),
                    note: "Iteration \(idx + 1)"
                )
            )
        }
        let allBackups = try await store.backups(forCardID: "card-one")
        let pinned = allBackups.filter(\.pinnedOriginal)
        let unpinnedPreWrite = allBackups.filter { !$0.pinnedOriginal && $0.direction == .preWriteBackup }
        XCTAssertEqual(pinned.count, 1)
        XCTAssertLessThanOrEqual(unpinnedPreWrite.count, WalletCacheConstants.defaultRollingBackupLimit)

        // Restoring pinned original after 10 replacements still restores exact original image!
        let finalOne = try await store.readCard(cardID: "card-one")
        _ = try await store.restoreOriginalCard(
            expectedCard: finalOne,
            cacheConflictPolicy: .requireReviewOnRegeneratedCache
        )
        XCTAssertEqual(
            try Data(contentsOf: cardsRoot.appendingPathComponent("card-one.pkpass/cardBackgroundCombined@3x.png")),
            origA
        )
    }

    // MARK: - Fixture Builders

    private func createPassFixture(
        cardID: String,
        organization: String,
        logoText: String,
        passTypeIdentifier: String,
        serialNumber: String,
        network: String,
        artworks: [(String, Data)],
        caches: [WalletCacheDirectoryKind: [String: Data]]
    ) throws {
        let fm = FileManager.default
        let passDir = cardsRoot.appendingPathComponent("\(cardID).pkpass", isDirectory: true)
        try fm.createDirectory(at: passDir, withIntermediateDirectories: true)

        let passJSON: [String: Any] = [
            "formatVersion": 1,
            "organizationName": organization,
            "logoText": logoText,
            "description": logoText,
            "passTypeIdentifier": passTypeIdentifier,
            "serialNumber": serialNumber,
            "paymentInformation": ["network": network]
        ]
        let passJSONData = try JSONSerialization.data(withJSONObject: passJSON, options: [.sortedKeys])
        try passJSONData.write(to: passDir.appendingPathComponent("pass.json"))
        try Data("{\"pass.json\":\"fixture-digest\"}".utf8).write(to: passDir.appendingPathComponent("manifest.json"))
        try Data("FAKE_APPLE_SIGNATURE_BYTES".utf8).write(to: passDir.appendingPathComponent("signature"))
        try makeSolidPNG(width: 87, height: 87, color: .darkGray).write(to: passDir.appendingPathComponent("icon@3x.png"))

        for (fileName, bytes) in artworks {
            try bytes.write(to: passDir.appendingPathComponent(fileName))
        }

        for (kind, leaves) in caches {
            let cacheDir = cardsRoot.appendingPathComponent("\(cardID)\(kind.rawValue)", isDirectory: true)
            try fm.createDirectory(at: cacheDir, withIntermediateDirectories: true)
            for (leafName, bytes) in leaves {
                try bytes.write(to: cacheDir.appendingPathComponent(leafName))
            }
        }
    }

    private func makeSolidPNG(width: Int, height: Int, color: UIColor) -> Data {
        let size = CGSize(width: width, height: height)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
        return image.pngData()!
    }

    private func makeSolidPDF(width: Int, height: Int, color: UIColor) -> Data {
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsPDFRenderer(bounds: CGRect(origin: .zero, size: size))
        return renderer.pdfData { context in
            context.beginPage()
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
        }
    }
}
