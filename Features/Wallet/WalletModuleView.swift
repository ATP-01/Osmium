import SwiftUI

struct WalletModuleView: View {
    private struct Selection: Identifiable {
        let id = UUID()
        let cards: [WalletCard]
    }

    let store: any WalletStoreProtocol
    let blobs: any BlobStoreProtocol
    @State private var cards: [WalletCard] = []
    @State private var issues: [WalletScanIssue] = []
    @State private var notice: String?
    @State private var scanning = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var editor: Selection?
    @State private var blockedJournals: [WalletTransactionJournal] = []
    @State private var resolvingJournalID: UUID?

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
                    Task { await scan() }
                } label: {
                    Label("重新扫描", systemImage: "arrow.clockwise")
                }
                .accessibilityIdentifier("wallet.scanButton")
                .disabled(scanning || selecting)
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
                                Image(systemName: selecting
                                      ? (selected.contains(card.id) ? "checkmark.circle.fill" : "circle")
                                      : "creditcard.fill")
                                    .foregroundStyle(.purple)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(card.displayName).foregroundStyle(.primary)
                                    Text([card.organization, card.network, String(card.id.suffix(6))]
                                        .filter { !$0.isEmpty }.joined(separator: " · "))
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
                        .disabled(selecting && !editable(card))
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
                                    Task { await resolve(journal, choice: .keepExternal) }
                                }
                                .disabled(resolvingJournalID != nil)
                                Button("恢复备份", role: .destructive) {
                                    Task { await resolve(journal, choice: .forceRestoreBackup) }
                                }
                                .disabled(resolvingJournalID != nil)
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
                        Text("\(issue.cardID)\n\(issue.reason)").font(.footnote)
                    }
                }
            }
        }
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
                .disabled(selected.isEmpty)
                .accessibilityIdentifier("wallet.editSelection")
                .padding()
            }
        }
        .task { await scan() }
        .sheet(item: $editor, onDismiss: { Task { await scan() } }) { selection in
            WalletEditorView(model: WalletEditorModel(store: store, blobs: blobs, selection: selection.cards))
        }
    }

    private func editable(_ card: WalletCard) -> Bool {
        card.primaryArtworkFileName != nil && card.replaceability.isReplaceable && !card.isBlockedForRecovery
    }

    private func status(_ card: WalletCard) -> String? {
        if card.isBlockedForRecovery { return "上次操作待恢复，暂不可更换" }
        switch card.replaceability {
        case .noReplaceableArtwork: return "没有可替换的卡面"
        case .realtimeMetalOnly: return "实时渲染，不支持静态卡面"
        case .replaceableWithRealtimeWarning: return "实时渲染可能影响显示"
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
        defer { resolvingJournalID = nil }
        do {
            _ = try await store.resolveBlockedTransaction(
                transactionID: journal.id,
                choice: choice
            )
            await scan()
        } catch {
            notice = walletMessage(error)
        }
    }

    private func scan() async {
        guard !scanning else { return }
        scanning = true
        defer { scanning = false }
        selected.removeAll()
        selecting = false
        cards = []
        issues = []
        notice = nil
        do {
            // Surface blocked transactions with a manual resolve entry
            // instead of only marking the card uneditable.
            blockedJournals = (try? await store.scanAndRecoverInterruptedTransactions())?
                .blockedForManualResolution ?? []
            let scan = try await store.scanCards()
            issues = scan.issues
            switch scan.capability {
            case .unavailable(let reason): notice = reason.message
            case .authorizedFixtureOnly: notice = "当前目录不是真机 Wallet，无法编辑。"
            case .verifiedDevicePasses:
                guard scan.rootOrigin.isRealDevicePassesRoot else {
                    notice = "当前环境无法访问真机 Wallet。"
                    return
                }
                cards = scan.cards
                if cards.isEmpty { notice = "没有可读取的卡片。" }
            }
        } catch {
            notice = walletMessage(error)
        }
    }
}
