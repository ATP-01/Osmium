import SwiftUI
import UIKit

struct WalletModuleView: View {
    private struct Selection: Identifiable {
        let id = UUID()
        let cards: [WalletCard]
    }

    let store: any WalletStoreProtocol
    let blobs: any BlobStoreProtocol
    @State private var cards: [WalletCard] = []
    /// Decoded once after the batch; body never re-decodes per render.
    @State private var thumbnailImages: [String: UIImage] = [:]
    @State private var issues: [WalletScanIssue] = []
    @State private var notice: String?
    @State private var scanning = false
    @State private var rescanAfterBatch = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var editor: Selection?
    @State private var blockedJournals: [WalletTransactionJournal] = []
    @State private var resolvingJournalID: UUID?
    @State private var resolveTask: Task<Void, Never>?
    @State private var rescanAfterResolve = false
    @State private var alertFailure: String?
    @State private var thumbnailNotice: String?
    @State private var recoveryNotice: String?
    /// Tracked so leaving the page cancels button/sheet-started
    /// scans too, not only the .task-started one (orphan lease).
    @State private var scanTask: Task<Void, Never>?
    /// Visibility, not task cancellation, decides whether a queued
    /// rescan still has a page: switching back before a cancelled
    /// scan unwinds must not strand the page on the spinner.
    @State private var isVisible = false

    var body: some View {
        List {
            Section {
                if scanning || (notice == nil && cards.isEmpty) {
                    ProgressView("正在读取 Wallet 卡片…")
                } else if let notice {
                    Label(notice, systemImage: "creditcard.trianglebadge.exclamationmark")
                        .accessibilityIdentifier("wallet.unavailable")
                } else {
                    LabeledContent("本机卡片", value: "\(cards.count) 张")
                }
                Button {
                    startScan()
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("wallet.scanButton")
                .disabled(scanning || selecting || resolvingJournalID != nil)
                if let recoveryNotice {
                    Label(recoveryNotice, systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote).foregroundStyle(.orange)
                        .accessibilityIdentifier("wallet.recoveryNotice")
                }
                if let thumbnailNotice {
                    Label(thumbnailNotice, systemImage: "photo.badge.exclamationmark")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("wallet.thumbnailNotice")
                }
            }

            if !cards.isEmpty {
                Section(selecting ? "选择要使用同一张图片的卡片" : "选择卡片查看卡面与备份") {
                    ForEach(cards) { card in
                        Button {
                            if selecting {
                                if !selected.insert(card.id).inserted { selected.remove(card.id) }
                            } else {
                                editor = Selection(cards: [card])
                            }
                        } label: {
                            HStack(spacing: 12) {
                                if selecting {
                                    Image(systemName: selected.contains(card.id)
                                          ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(.purple)
                                }
                                cardFaceThumbnail(card)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(card.displayName).foregroundStyle(.primary)
                                    Text(cardSubtitle(card))
                                        .font(.caption).foregroundStyle(.secondary)
                                    if let detail = status(card) {
                                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if !selecting {
                                    Image(systemName: "chevron.right").font(.caption).foregroundStyle(.secondary)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        // No-artwork cards still open (detail/backup state);
                        // only multi-select editing requires editable artwork.
                        // Rows wait out the thumbnail batch: opening the
                        // editor mid-batch could strand a stale list when
                        // the dismiss rescan collides with the batch.
                        .disabled(scanning || resolvingJournalID != nil || (selecting && !editable(card)))
                        .accessibilityIdentifier("wallet.card.\(card.id)")
                        .accessibilityAddTraits(selected.contains(card.id) ? .isSelected : [])
                    }
                }
            }
            if !blockedJournals.isEmpty {
                Section("待手动恢复的操作") {
                    ForEach(blockedJournals) { journal in
                        VStack(alignment: .leading, spacing: 6) {
                            Text("卡片 \(String(journal.cardIdentity.cardID.suffix(6)))")
                                .font(.subheadline.weight(.medium))
                            if let message = journal.errorMessage {
                                Text(message)
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            HStack {
                                Button("保留当前状态") {
                                    guard resolvingJournalID == nil else { return }
                                    resolvingJournalID = journal.id
                                    resolveTask = Task { await resolve(journal, choice: .keepExternal) }
                                }
                                .disabled(scanning || resolvingJournalID != nil)
                                Button("恢复备份", role: .destructive) {
                                    guard resolvingJournalID == nil else { return }
                                    resolvingJournalID = journal.id
                                    resolveTask = Task { await resolve(journal, choice: .forceRestoreBackup) }
                                }
                                .disabled(scanning || resolvingJournalID != nil)
                            }
                            .font(.footnote)
                        }
                        .accessibilityIdentifier("wallet.blocked.\(journal.id.uuidString)")
                    }
                }
            }
            if !issues.isEmpty {
                Section("未能读取的卡片") {
                    ForEach(issues, id: \.cardID) { issue in
                        Text("\(String(issue.cardID.suffix(6)))\n\(issue.reason)").font(.footnote)
                    }
                }
            }
        }
        .failureAlert(message: $alertFailure)
        .accessibilityIdentifier("module.detail.wallet")
        .navigationTitle("module.d1.wallet")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if cards.filter({ editable($0) }).count > 1 {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(selecting ? "取消" : "多选") {
                        selected.removeAll()
                        selecting.toggle()
                    }
                    .disabled(scanning || resolvingJournalID != nil || alertFailure != nil)
                    .accessibilityIdentifier("wallet.select")
                }
            }
        }
        .safeAreaInset(edge: .bottom) {
            if selecting {
                Button("编辑所选卡面（\(selected.count)）") {
                    editor = Selection(cards: cards.filter { selected.contains($0.id) })
                }
                .buttonStyle(.borderedProminent)
                .disabled(selected.isEmpty || alertFailure != nil)
                .accessibilityIdentifier("wallet.editSelection")
                .padding()
            }
        }
        .task { await scan() }
        .onAppear { isVisible = true }
        .onDisappear {
            isVisible = false
            scanTask?.cancel()
            scanTask = nil
            rescanAfterBatch = false
        }
        .sheet(item: $editor, onDismiss: {
            if scanning { rescanAfterBatch = true } else { startScan() }
        }) { selection in
            WalletEditorView(model: WalletEditorModel(store: store, blobs: blobs, selection: selection.cards))
        }
    }

    /// Current card face, batch-read under one lease after the scan.
    /// Absent thumbnail (no artwork, unreadable, changed mid-read, or
    /// still loading) shows a plain placeholder — never a fake face.
    @ViewBuilder
    private func cardFaceThumbnail(_ card: WalletCard) -> some View {
        if let image = thumbnailImages[card.id] {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 64, height: 41)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityLabel(Text("wallet.face.current"))
                .accessibilityIdentifier("wallet.thumb.\(card.id)")
        } else {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(Color.secondary.opacity(0.15))
                .frame(width: 64, height: 41)
                .overlay {
                    Image(systemName: "creditcard")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel(Text(LocalizedStringKey(
                        scanning ? "wallet.face.loading" : "wallet.face.unavailable")))
                .accessibilityIdentifier(scanning
                    ? "wallet.thumbLoading.\(card.id)"
                    : "wallet.thumbPlaceholder.\(card.id)")
        }
    }

    /// Duplicate cards (same bank/name) stay distinguishable: face
    /// thumbnail + tail digits when the pass publishes them + short
    /// ID + directory update date. Nothing fabricated when absent.
    private func cardSubtitle(_ card: WalletCard) -> String {
        var parts = [card.organization, card.network]
        if let tail = card.tailDigits {
            parts.append(String(
                format: NSLocalizedString("wallet.card.tail_format", comment: ""), tail))
        }
        // Human-readable ordinal only where it earns its place:
        // same-name duplicates (the raw ID tail read as gibberish).
        let duplicates = cards.filter { $0.displayName == card.displayName }
        if duplicates.count > 1,
           let index = duplicates.firstIndex(where: { $0.id == card.id }) {
            parts.append(String(
                format: NSLocalizedString(
                    "wallet.card.duplicate_format", comment: ""),
                Int64(index + 1)))
        }
        if let modified = card.directoryModifiedAt {
            parts.append(String(
                format: NSLocalizedString("wallet.card.updated_format", comment: ""),
                modified.formatted(date: .abbreviated, time: .shortened)))
        }
        return parts.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func editable(_ card: WalletCard) -> Bool {
        card.primaryArtworkFileName != nil && card.replaceability.isReplaceable && !card.isBlockedForRecovery
    }

    private func status(_ card: WalletCard) -> String? {
        if card.isBlockedForRecovery { return "上次操作待恢复，暂不可更换" }
        switch card.replaceability {
        case .noReplaceableArtwork: return "没有可替换的卡面"
        case .realtimeMetalOnly: return "实时渲染，不支持静态卡面"
        // Yuhao 0.3.10: no realtime-render line in list rows;
        // falls through to refresh state.
        case .replaceableWithRealtimeWarning: break
        case .replaceable: break
        }
        switch card.displayRefreshState {
        case .writtenAwaitingWalletReopen, .restoredAwaitingWalletReopen: return "请重新打开 Wallet 查看"
        case .cacheRegenerated: return "Wallet 已重新生成缓存"
        default: return nil
        }
    }

    private func resolve(_ journal: WalletTransactionJournal, choice: ManualRecoveryChoice) async {
        resolvingJournalID = journal.id
        defer {
            resolvingJournalID = nil
            resolveTask = nil
            if rescanAfterResolve {
                rescanAfterResolve = false
                if isVisible { startScan() }
            }
        }
        do {
            _ = try await store.resolveBlockedTransaction(
                transactionID: journal.id,
                choice: choice
            )
            // The resolve write always completes; its trailing scan
            // goes through startScan so it stays tracked/cancellable
            // if the page is left mid-scan (no orphan lease).
            if isVisible { startScan() }
        } catch is CancellationError {
            // Resolve is never cancelled by leaving the page (the
            // write must complete); a cancellation here is still
            // not a user-facing failure.
        } catch {
            // Popup, not an off-screen notice a scan can overwrite.
            alertFailure = walletMessage(error)
        }
    }

    private func startScan() {
        // Claim synchronously: a second startScan in the same turn
        // must queue a rescan, never overwrite scanTask and orphan
        // the task actually running the scan.
        guard claimScan() else { return }
        scanTask = Task { await scanClaimed() }
    }

    /// Synchronous claim shared by startScan and the .task entry.
    private func claimScan() -> Bool {
        // No scan concurrent with a resolve write (reappear .task
        // included): queue it for after the resolve instead.
        guard resolvingJournalID == nil else {
            rescanAfterResolve = true
            return false
        }
        guard !scanning else {
            // A resolve/sheet-dismiss landing mid-batch must not be
            // silently dropped: queue one rescan after the batch.
            rescanAfterBatch = true
            return false
        }
        scanning = true
        return true
    }

    private func scan() async {
        guard claimScan() else { return }
        await scanClaimed()
    }

    private func scanClaimed() async {
        defer {
            scanning = false
            if rescanAfterBatch {
                rescanAfterBatch = false
                // Page gone: no orphan scan+lease with no UI. Page
                // back already (this scan was cancelled by an earlier
                // disappear): the queued rescan is the new
                // appearance's scan and must run.
                if isVisible {
                    startScan()
                }
            }
        }
        selected.removeAll()
        selecting = false
        cards = []
        thumbnailImages = [:]
        thumbnailNotice = nil
        recoveryNotice = nil
        issues = []
        notice = nil
        do {
            // Surface blocked transactions with a manual resolve entry
            // instead of only marking the card uneditable.
            do {
                blockedJournals = try await store
                    .scanAndRecoverInterruptedTransactions()
                    .blockedForManualResolution
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                // Never masquerade a recovery failure as "none blocked";
                // independent channel so scan outcome cannot overwrite it.
                blockedJournals = []
                recoveryNotice = walletMessage(error)
            }
            let scan = try await store.scanCards()
            issues = scan.issues
            switch scan.capability {
            case .unavailable(let reason):
                // Hard denial voids past evidence; transient
                // backend failure does not.
                if case .permissionDenied(detail: _) = reason {
                    WalletAccessEvidence.clear()
                }
                notice = reason.message
            case .authorizedFixtureOnly: notice = "当前目录不是真机 Wallet，无法编辑。"
            case .verifiedDevicePasses:
                guard scan.rootOrigin.isRealDevicePassesRoot else {
                    notice = "当前环境无法访问真机 Wallet。"
                    return
                }
                try Task.checkCancellation()
                cards = scan.cards
                if cards.isEmpty {
                    // An empty root proves nothing about card
                    // access: only a real device scan that
                    // actually loaded cards records read evidence.
                    // Write stays unverified until a replacement
                    // receipt proves it (see WalletAccessEvidence).
                    notice = NSLocalizedString("wallet.notice.no_readable_cards", comment: "")
                } else {
                    WalletAccessEvidence.recordReadVerified()
                    let batch = await store.readPrimaryArtworkThumbnails(
                        for: cards, maxDimension: 256
                    )
                    // Cancelled scan must not publish partial faces.
                    try Task.checkCancellation()
                    thumbnailImages = batch.thumbnails.compactMapValues { UIImage(data: $0) }
                    thumbnailNotice = batch.failureMessage.map {
                        String(format: NSLocalizedString("wallet.notice.thumbnail_failed_format", comment: ""), $0)
                    }
                }
            }
        } catch is CancellationError {
            // .task cancelled by leaving the page; no failure notice.
        } catch {
            if !Task.isCancelled {
                notice = walletMessage(error)
            }
        }
    }
}
