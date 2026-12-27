import Foundation
import Observation

extension WalletUnavailabilityReason {
    var message: String {
        switch self {
        case .simulatorUnsupported: "模拟器无法访问真机 Wallet。请在已授权的设备上打开。"
        case .authorizationRequired(let detail): "需要 Wallet 访问授权。\(detail)"
        case .passesRootNotFound: "未找到 Wallet 卡片目录。"
        case .noCardsInstalled: "Wallet 中还没有卡片。添加卡片后请重新扫描。"
        case .permissionDenied(let detail): "没有访问权限。\(detail)"
        case .backendUnavailable(let detail): "无法连接 Wallet。\(detail)"
        }
    }
}

func walletMessage(_ error: Error) -> String {
    guard let error = error as? WalletError else { return error.localizedDescription }
    switch error {
    case .capabilityUnavailable(let reason): return reason.message
    case .rollbackFailed(_, let original, let rollback):
        return "回滚失败，请先检查卡片状态。\n\(original)\n\(rollback)"
    case .rereadVerificationFailed(let target, let reason): return "回读校验失败（\(target)）\(reason)"
    case .regeneratedCacheRequiresReview: return "Wallet 已重新生成缓存。请确认是否备份并恢复原缓存。"
    case .cardBlockedForRecovery: return "上次操作需要恢复，已暂停写入。"
    case .baselineMismatch, .cardIdentityMismatch: return "卡片已变化，请关闭编辑器并重新选择。"
    case .imageDecodeFailed: return "无法读取图片，请换一张图片。"
    default: return error.localizedDescription
    }
}

private enum WalletPreview {
    // Detached: validate+decode+render+PNG-encode must not block
    // the main actor per selected card (stage 15).
    static func thumbnail(_ data: Data, format: WalletArtworkFormat) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            guard let png = CoreGraphicsWalletArtworkCodec().renderThumbnail(
                artworkData: data, format: format, maxDimension: 800
            ) else { throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.face.cannot_preview", comment: "")) }
            return png
        }.value
    }

    static func render(_ source: Data, resource: WalletArtworkResource) async throws -> Data {
        try await Task.detached(priority: .userInitiated) {
            let codec = CoreGraphicsWalletArtworkCodec()
            _ = try codec.validateSourceImage(source)
            let rendered = try codec.renderReplacement(
                sourceImageData: source, format: resource.format,
                targetSize: resource.targetRenderSize
            )
            guard let png = codec.renderThumbnail(
                artworkData: rendered, format: resource.format, maxDimension: 800
            ) else { throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.face.cannot_preview", comment: "")) }
            return png
        }.value
    }
}

@MainActor
@Observable
final class WalletEditorModel {
    struct Item: Identifiable {
        let card: WalletCard
        /// Nil for no-artwork cards: detail/backup still opens,
        /// editing/restore honestly unavailable (stage 13).
        let resource: WalletArtworkResource?
        /// Nil when the current face cannot preview (corrupt or
        /// changed mid-read); restore-original stays reachable.
        let current: Data?
        let previewError: String?
        var id: String { card.id }
    }

    enum Draft {
        case replace(Data)
        case restore(UUID)
    }

    enum Result {
        case verified(String)
        case failure(String)
        case nonDevice
    }

    private let store: any WalletStoreProtocol
    private let blobs: any BlobStoreProtocol
    private let selection: [WalletCard]
    private(set) var items: [Item] = []
    private(set) var history: [WalletBackupManifest] = []
    private(set) var original: WalletBackupManifest?
    private(set) var historyError: String? {
        didSet { if historyError != nil { failureToken &+= 1 } }
    }
    private(set) var failureToken = 0
    private(set) var draft: Draft?
    private(set) var previews: [String: Data] = [:]
    private(set) var results: [String: Result] = [:]
    private(set) var busy = false
    private(set) var errorMessage: String? {
        didSet { if errorMessage != nil { failureToken &+= 1 } }
    }
    var restoreCache = false

    init(store: any WalletStoreProtocol, blobs: any BlobStoreProtocol, selection: [WalletCard]) {
        self.store = store
        self.blobs = blobs
        self.selection = selection
    }

    var pending: [Item] { items.filter { previews[$0.id] != nil } }
    var canApply: Bool { !busy && draft != nil && !pending.isEmpty }
    var canEdit: Bool {
        !items.isEmpty && items.allSatisfy {
            $0.resource != nil
                && $0.card.replaceability.isReplaceable && !$0.card.isBlockedForRecovery
        } && results.isEmpty
    }

    func load() async {
        guard !busy, items.isEmpty else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        historyError = nil
        do {
            var loaded: [Item] = []
            for selected in selection {
                let card = try await store.readCard(cardID: selected.id)
                // Identity mismatch stays fatal; missing/corrupt
                // preview degrades per item instead of dead-ending
                // the whole sheet (and blocking restore, the remedy
                // for a corrupt face) — stage 13.
                guard selected.identity.matchesCoreIdentity(card.identity) else {
                    throw WalletError.ioFailed(NSLocalizedString("wallet.error.card_changed_rescan", comment: ""))
                }
                guard let resource = card.artworkResources.first(
                    where: { $0.fileName == card.primaryArtworkFileName })
                else {
                    loaded.append(Item(
                        card: card, resource: nil, current: nil,
                        previewError: NSLocalizedString("wallet.face.no_static_file", comment: "")))
                    continue
                }
                do {
                    let data = try await store.readArtworkData(
                        cardID: card.id, fileName: resource.fileName)
                    guard TextDiffEngine.sha256Hex(data) == resource.sha256 else {
                        throw WalletError.ioFailed(NSLocalizedString("wallet.error.face_changed_reload", comment: ""))
                    }
                    let png = try await WalletPreview.thumbnail(data, format: resource.format)
                    loaded.append(Item(
                        card: card, resource: resource, current: png, previewError: nil))
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    loaded.append(Item(
                        card: card, resource: resource, current: nil,
                        previewError: walletMessage(error)))
                }
            }
            items = loaded
            // No read-evidence recording here: readCard carries no
            // root-origin proof, so a fixture/non-device store
            // could mint "read verified" for the banner. The
            // module scan (real device, non-empty) and the banner
            // probe already recorded it before the editor opens.
        } catch is CancellationError {
            // Navigation cancelled the work; not a failure.
            return
        } catch { errorMessage = walletMessage(error) }
        // History/original load even when preview degraded or the
        // card has no artwork: "查看卡面与备份" must not dead-end.
        if selection.count == 1, let selected = selection.first {
            let card = items.first?.card ?? selected
            do {
                history = try await store.backups(forCardID: card.id)
                    .filter { card.identity.matchesCoreIdentity($0.cardIdentity) }
                    .sorted { $0.createdAt > $1.createdAt }
                if let backup = try await store.originalBackup(forCardID: card.id),
                   backup.pinnedOriginal, card.identity.matchesCoreIdentity(backup.cardIdentity) {
                    original = backup
                }
            } catch is CancellationError {
                // Navigation cancelled the load; not a failure.
            } catch { historyError = walletMessage(error) }
        }
    }

    func prepareImage(_ read: @MainActor () async throws -> Data) async {
        guard canEdit, !busy else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            let source = try await read()
            var rendered: [String: Data] = [:]
            for item in items {
                guard let resource = item.resource else {
                    throw WalletError.ioFailed(NSLocalizedString("wallet.error.no_replaceable_face", comment: ""))
                }
                rendered[item.id] = try await WalletPreview.render(source, resource: resource)
            }
            previews = rendered
            draft = .replace(source)
            restoreCache = false
        } catch is CancellationError {
            // Navigation cancelled the work; not a failure.
        } catch { errorMessage = walletMessage(error) }
    }

    func prepareRestore() async {
        guard !busy, items.count == 1, let item = items.first,
              let resource = item.resource, let original,
              item.card.replaceability.isReplaceable,
              !item.card.isBlockedForRecovery, results.isEmpty
        else { return }
        busy = true
        defer { busy = false }
        errorMessage = nil
        do {
            guard let entry = original.artworkEntries.first(where: { $0.target == resource.fileName }),
                  entry.existed, let digest = entry.storage else {
                throw WalletError.ioFailed("原始备份中缺少对应卡面。")
            }
            guard entry.size <= 32 * 1024 * 1024 else {
                throw WalletError.ioFailed(NSLocalizedString("wallet.error.original_face_oversize", comment: ""))
            }
            let data = try await blobs.read(digest: digest, maxBytes: 32 * 1024 * 1024)
            guard TextDiffEngine.sha256Hex(data) == entry.sha256 else {
                throw WalletError.ioFailed("原始卡面校验失败。")
            }
            let png = try await WalletPreview.thumbnail(data, format: resource.format)
            previews = [item.id: png]
            draft = .restore(original.id)
        } catch is CancellationError {
            // Navigation cancelled the work; not a failure.
        } catch { errorMessage = walletMessage(error) }
    }

    func discard() {
        guard !busy else { return }
        previews.removeAll()
        draft = nil
        restoreCache = false
        errorMessage = nil
        results = results.filter { _, value in
            if case .failure = value { return false }
            return true
        }
    }

    func apply() async {
        guard canApply, let draft else { return }
        let targets = pending
        busy = true
        errorMessage = nil
        defer {
            busy = false
            if previews.isEmpty { self.draft = nil }
        }
        do {
            switch draft {
            case .replace(let source):
                let requests = targets.map { WalletReplaceRequest(expectedCard: $0.card, sourceImageData: source) }
                if requests.count == 1 {
                    let receipt = try await store.replaceCardArtwork(requests[0])
                    record(receipt, for: targets[0])
                } else {
                    let report = try await store.replaceCardsBatch(requests, stopOnFailure: false)
                    for item in targets {
                        results[item.id] = .failure("未收到此卡的处理结果。")
                    }
                    for result in report.results {
                        switch result {
                        case .succeeded(let receipt):
                            if let item = targets.first(where: { $0.id == receipt.cardID }) {
                                record(receipt, for: item)
                            }
                        case .failed(let id, let message) where previews[id] != nil:
                            results[id] = .failure(message)
                        case .skipped(let id, let reason) where previews[id] != nil:
                            results[id] = .failure("已跳过。\(reason)")
                        default: break
                        }
                    }
                }
            case .restore(let version):
                let card = targets[0].card
                guard targets.count == 1, let current = try await store.originalBackup(forCardID: card.id),
                      current.id == version, current.cardIdentity.matchesCoreIdentity(card.identity) else {
                    throw WalletError.ioFailed("原始备份已变化，请重新选择卡片。")
                }
                let receipt = try await store.restoreOriginalCard(
                    expectedCard: card,
                    cacheConflictPolicy: restoreCache ? .backupAndRestoreOriginal : .requireReviewOnRegeneratedCache,
                    idempotencyKey: UUID().uuidString
                )
                guard receipt.cardID == card.id, receipt.cardIdentity.matchesCoreIdentity(card.identity),
                      receipt.restoredFromVersionID == version, !receipt.restoredArtworkFiles.isEmpty else {
                    throw WalletError.ioFailed("恢复回执与预览不一致，请检查卡面。")
                }
                finish(card.id, device: receipt.isRealDevicePassesRoot, message: "原图已恢复并校验")
            }
        } catch {
            for item in targets { results[item.id] = .failure(walletMessage(error)) }
        }
    }

    private func record(_ receipt: WalletApplyReceipt, for item: Item) {
        guard receipt.cardID == item.id, receipt.cardIdentity.matchesCoreIdentity(item.card.identity),
              !receipt.writtenArtworkFiles.isEmpty else {
            results[item.id] = .failure("写入回执与卡面不一致，请检查卡片。")
            return
        }
        finish(item.id, device: receipt.isRealDevicePassesRoot, message: "新卡面已写入并校验")
    }

    private func finish(_ id: String, device: Bool, message: String) {
        previews[id] = nil
        #if targetEnvironment(simulator)
        results[id] = .nonDevice
        #else
        if device {
            // Receipt only issues after write + readback on the
            // real device Passes root: write is now verified.
            WalletAccessEvidence.recordWriteVerified()
        }
        results[id] = device ? .verified(message) : .nonDevice
        #endif
    }
}
