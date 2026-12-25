import UIKit
import XCTest
@testable import Osmium

private actor EditorStore: WalletStoreProtocol, BlobStoreProtocol {
    let cards: [WalletCard]
    let image: Data
    let original: WalletBackupManifest
    private(set) var calls: [String] = []
    private var failNext = false
    private var onWrite: (@Sendable () async -> Void)?

    func pauseWrites(_ operation: @escaping @Sendable () async -> Void) {
        onWrite = operation
    }

    init(image: Data) {
        self.image = image
        let hash = TextDiffEngine.sha256Hex(image)
        let resource = WalletArtworkResource(
            fileName: "strip.png", stem: .strip, format: .png, scale: .scale1x,
            sha256: hash, bytes: Int64(image.count), dimensions: WalletPixelSize(width: 32, height: 20)
        )
        let fixtures = ["a", "b", "c"].map { id in
            WalletCard(
                identity: WalletCardIdentity(deviceID: "fixture", cardID: id, passTypeIdentifier: "test",
                                             serialNumber: id, passJSONDigest: hash),
                passDirectoryName: "\(id).pkpass", organization: "", title: id, descriptionText: "", network: "",
                artworkResources: [resource], cacheResources: [], primaryArtworkFileName: resource.fileName,
                primaryArtworkDigest: hash, baselineCompositeDigest: hash, replaceability: .replaceable(artworkCount: 1),
                appliedAt: nil, cacheRegeneratedAt: nil, displayRefreshState: .original, isBlockedForRecovery: false
            )
        }
        cards = fixtures
        original = WalletBackupManifest(
            deviceRef: "fixture", cardID: "a", cardName: "a", cardIdentity: fixtures[0].identity,
            direction: .preWriteBackup, baseDigest: hash, taskID: UUID(), pinnedOriginal: true,
            entries: [WalletBackupManifestEntry(kind: .artwork, target: resource.fileName, existed: true,
                                                storage: hash, size: resource.bytes, sha256: hash, metadata: .init())]
        )
    }

    func failOnce() { failNext = true }

    func readCard(cardID: String) throws -> WalletCard {
        guard let card = cards.first(where: { $0.id == cardID }) else { throw WalletError.cardNotFound(cardID: cardID) }
        return card
    }

    func readArtworkData(cardID: String, fileName: String) -> Data { image }
    func read(digest: String) -> Data { image }
    func backups(forCardID id: String) -> [WalletBackupManifest] { id == "a" ? [original] : [] }
    func originalBackup(forCardID id: String) -> WalletBackupManifest? { backups(forCardID: id).first }

    private var file: WalletVerifiedFileResult {
        WalletVerifiedFileResult(kind: .artwork, target: "strip.png", existed: true,
                                 sha256: TextDiffEngine.sha256Hex(image), bytes: Int64(image.count), verifiedDimensions: nil)
    }

    func replaceCardArtwork(_ request: WalletReplaceRequest) async throws -> WalletApplyReceipt {
        let card = request.expectedCard
        calls.append(card.id)
        await onWrite?()
        if failNext {
            failNext = false
            throw WalletError.rollbackFailed(cardID: card.id, originalError: "verification", rollbackError: "rollback")
        }
        return WalletApplyReceipt(
            taskID: UUID(), transactionID: UUID(), cardID: card.id, cardIdentity: card.identity,
            backupVersionID: original.id, committedVersionID: UUID(), writtenArtworkFiles: [file],
            invalidatedCacheFiles: [], missingCacheTargets: [], primaryArtworkDigest: file.sha256 ?? "",
            isRealDevicePassesRoot: false, displayRefreshState: .writtenAwaitingWalletReopen
        )
    }

    func replaceCardsBatch(_ requests: [WalletReplaceRequest], stopOnFailure: Bool) async throws -> WalletBatchReplaceReport {
        var results: [WalletBatchReplaceItemResult] = []
        for request in requests {
            if request.expectedCard.id == "b" {
                calls.append("b")
                results.append(.failed(cardID: "b", errorDescription: "verification"))
            } else {
                results.append(.succeeded(try await replaceCardArtwork(request)))
            }
        }
        return WalletBatchReplaceReport(parentTaskID: UUID(), results: results, stoppedEarlyOnFailure: false)
    }

    func restoreOriginalCard(expectedCard: WalletCard, cacheConflictPolicy: WalletCacheConflictPolicy,
                             idempotencyKey: String) -> WalletRestoreReceipt {
        calls.append("restore-\(expectedCard.id)-\(cacheConflictPolicy.rawValue)")
        return WalletRestoreReceipt(
            taskID: UUID(), transactionID: UUID(), cardID: expectedCard.id, cardIdentity: expectedCard.identity,
            restoredFromVersionID: original.id, preRestoreBackupVersionID: UUID(), committedVersionID: UUID(),
            restoredArtworkFiles: [file], restoredCacheFiles: [], regeneratedCachesDetected: [],
            isRealDevicePassesRoot: false, displayRefreshState: .restoredAwaitingWalletReopen
        )
    }

    func probeCapability() -> WalletCapabilityState { .unavailable(reason: .simulatorUnsupported) }
    func scanCards() throws -> WalletScanResult { throw WalletError.ioFailed("unexpected scan") }
    func inspectCacheRegeneration(for card: WalletCard) throws -> WalletCacheInspection { throw unexpected }
    func restoreCard(_ request: WalletRestoreRequest) throws -> WalletRestoreReceipt { throw unexpected }
    func scanAndRecoverInterruptedTransactions() throws -> WalletRecoveryReport { throw unexpected }
    func resolveBlockedTransaction(transactionID: UUID, choice: ManualRecoveryChoice) throws -> WalletTransactionJournal {
        throw unexpected
    }
    private var unexpected: WalletError { .ioFailed("unexpected operation") }
    func store(data: Data) throws -> BlobRecord { throw unexpected }
    func verify(digest: String) throws -> Bool { throw unexpected }
    func record(for digest: String) throws -> BlobRecord? { throw unexpected }
    func decrementRef(digest: String) throws { throw unexpected }
}

@MainActor
final class WalletEditorModelTests: XCTestCase {
    private func image(_ color: UIColor) -> Data {
        let rect = CGRect(x: 0, y: 0, width: 32, height: 20)
        return UIGraphicsImageRenderer(size: rect.size).pngData { context in
            color.setFill()
            context.fill(rect)
        }
    }

    private func editor(count: Int = 1) async -> (EditorStore, WalletEditorModel) {
        let store = EditorStore(image: image(.blue))
        let cards = await store.cards
        let model = WalletEditorModel(store: store, blobs: store, selection: Array(cards.prefix(count)))
        await model.load()
        return (store, model)
    }

    func testDiscardAndRollbackKeepWritesExplicit() async {
        let (store, model) = await editor()
        let source = image(.red)
        await model.prepareImage { source }
        XCTAssertTrue(model.canApply)
        model.discard()
        await model.apply()
        let before = await store.calls
        XCTAssertTrue(before.isEmpty)
        await model.prepareImage { source }
        let preview = model.previews
        await store.failOnce()
        await model.apply()
        guard case .failure(let message) = model.results["a"] else { return XCTFail("Missing failure") }
        XCTAssertTrue(message.contains("rollback"))
        XCTAssertEqual(model.previews, preview)
        XCTAssertTrue(model.canApply)
        await model.apply()
        await model.apply()
        let calls = await store.calls
        XCTAssertEqual(calls, ["a", "a"])
        XCTAssertFalse(model.canApply)
        guard case .nonDevice = model.results["a"] else { return XCTFail("Unexpected device result") }
    }

    func testDuplicateApplyWhileWriteIsInFlight() async {
        let (store, model) = await editor()
        let source = image(.red)
        await model.prepareImage { source }
        guard model.canApply else { return XCTFail("Missing draft") }
        let started = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        await store.pauseWrites {
            started.continuation.finish()
            for await _ in release.stream {}
        }
        let submission = Task { await model.apply() }
        for await _ in started.stream {}
        XCTAssertFalse(model.canApply)
        await model.apply()
        release.continuation.finish()
        await submission.value
        let calls = await store.calls
        XCTAssertEqual(calls, ["a"])
    }

    func testPartialBatchRetriesOnlyFailedCard() async {
        let (store, model) = await editor(count: 2)
        let source = image(.green)
        await model.prepareImage { source }
        XCTAssertEqual(model.pending.map(\.id), ["a", "b"])
        await model.apply()
        XCTAssertEqual(model.pending.map(\.id), ["b"])
        guard case .failure("verification") = model.results["b"] else { return XCTFail("Missing verification error") }
        await model.apply()
        let calls = await store.calls
        XCTAssertEqual(calls, ["a", "b", "b"])
        XCTAssertNil(model.draft)
    }

    func testDiscardAfterPartialFailureDoesNotResubmitOrEraseReceipt() async {
        let (store, model) = await editor(count: 2)
        let source = image(.green)
        await model.prepareImage { source }
        await model.apply()
        XCTAssertTrue(model.canApply)
        XCTAssertEqual(model.pending.map(\.id), ["b"])
        model.discard()
        XCTAssertNil(model.draft)
        XCTAssertTrue(model.previews.isEmpty)
        XCTAssertFalse(model.canApply)
        XCTAssertNil(model.results["b"])
        guard case .nonDevice = model.results["a"] else { return XCTFail("Missing non-device receipt") }
        await model.apply()
        let calls = await store.calls
        XCTAssertEqual(calls, ["a", "b"])
    }

    func testRestoreIsIndividualAndCacheChoiceIsLocal() async {
        let (store, model) = await editor()
        XCTAssertEqual(model.history.count, 1)
        await model.prepareRestore()
        model.restoreCache = true
        let before = await store.calls
        XCTAssertTrue(before.isEmpty)
        XCTAssertNotNil(model.previews["a"])
        await model.apply()
        let calls = await store.calls
        XCTAssertEqual(calls, ["restore-a-backupAndRestoreOriginal"])
        XCTAssertNil(model.draft)
    }

    func testProductionAdapterWithoutProviderCannotWrite() async {
        let access = DeviceWalletRootAccess(provider: nil)
        do {
            _ = try await access.acquireCardsRoot(forWrite: true)
            XCTFail("Unexpected lease")
        } catch WalletError.capabilityUnavailable { }
        catch { XCTFail(error.localizedDescription) }
    }
}
