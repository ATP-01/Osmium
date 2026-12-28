import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct WalletEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: WalletEditorModel
    @State private var photo: PhotosPickerItem?
    @State private var cropSource: CropSource?
    @State private var importingPhoto = false

    private struct CropSource: Identifiable {
        let id = UUID()
        let data: Data
    }
    @State private var confirmDiscard = false
    @State private var showOutcome = false
    @State private var alertFailure: String?
    @State private var alertToken = 0

    private func mirrorFailure(_ failure: String) {
        if alertFailure == failure {
            alertToken &+= 1
        } else {
            alertFailure = failure
        }
    }

    private var hasFailedDraft: Bool {
        model.draft != nil && !model.results.isEmpty
    }

    init(model: WalletEditorModel) {
        _model = State(initialValue: model)
    }

    var body: some View {
        NavigationStack {
            List {
                if model.busy || importingPhoto {
                    ProgressView(model.draft == nil ? "正在准备卡面…" : "正在处理，请稍候…")
                }
                if let error = model.errorMessage {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.red)
                        if model.items.isEmpty {
                            Button("重新读取") { Task { await model.load() } }
                                .accessibilityIdentifier("wallet.reload")
                        }
                    }
                }
                if !model.results.isEmpty { results }
                if model.canEdit { actions }
                if case .restore = model.draft {
                    Section {
                        Toggle("备份当前缓存并恢复原缓存", isOn: $model.restoreCache)
                            .accessibilityIdentifier("wallet.restoreCache")
                    } footer: {
                        Text("关闭时，若 Wallet 已重新生成缓存，恢复会暂停。")
                    }
                }
                ForEach(model.items) { item in
                    Section {
                        if let current = item.current {
                            artwork(current, title: model.results.isEmpty ? NSLocalizedString("wallet.face.current", comment: "") : NSLocalizedString("wallet.face.before", comment: ""), id: "current.\(item.id)")
                        } else {
                            Label(item.previewError ?? NSLocalizedString("wallet.face.cannot_preview", comment: ""),
                                  systemImage: "creditcard.trianglebadge.exclamationmark")
                                .font(.footnote).foregroundStyle(.secondary)
                                .accessibilityIdentifier("wallet.currentUnavailable.\(item.id)")
                        }
                        if let preview = model.previews[item.id] {
                            artwork(preview, title: proposalTitle, id: "proposed.\(item.id)")
                        }
                    } header: {
                        Text("\(item.card.displayName) · \(String(item.id.suffix(6)))")
                    }
                }
                if model.items.count == 1 && model.results.isEmpty { history }
            }
            .disabled(model.busy || importingPhoto)
            .navigationTitle(model.items.count > 1 ? "批量更换卡面" : "卡面与备份")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(hasFailedDraft ? "放弃" : (model.draft == nil ? "关闭" : "取消")) {
                        if model.draft == nil { dismiss() } else { confirmDiscard = true }
                    }
                    .disabled(model.busy || importingPhoto || alertFailure != nil)
                    .accessibilityIdentifier(hasFailedDraft ? "wallet.discard" : "wallet.close")
                }
                if model.draft != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(hasFailedDraft ? "重试应用" : "应用") {
                            Task {
                                guard model.canApply, !importingPhoto else { return }
                                await model.apply()
                                showOutcome = true
                            }
                        }
                            .disabled(!model.canApply || importingPhoto || alertFailure != nil)
                            .accessibilityIdentifier("wallet.apply")
                    }
                }
            }
            .alert(outcomeTitle, isPresented: $showOutcome) {
                Button("好", role: .cancel) {}
            } message: {
                Text(outcomeMessage)
            }
            .confirmationDialog("放弃尚未应用的更改？", isPresented: $confirmDiscard, titleVisibility: .visible) {
                Button("放弃更改", role: .destructive) {
                    model.discard()
                    dismiss()
                }
                Button("继续编辑", role: .cancel) {}
            }
        }
        .sheet(item: $cropSource) { source in
            WalletCropView(sourceData: source.data) { cropped in
                Task { await model.prepareImage { cropped } }
            }
        }
        .interactiveDismissDisabled(model.busy || importingPhoto || model.draft != nil || alertFailure != nil)
        .task { await model.load() }
        .onChange(of: model.failureToken) { _, _ in
            if let failure = model.errorMessage ?? model.historyError {
                mirrorFailure(failure)
            }
        }
        .failureAlert(message: $alertFailure, token: alertToken)
        .onChange(of: photo) { _, item in
            guard let item, model.canEdit, !model.busy,
                  !importingPhoto else { photo = nil; return }
            importingPhoto = true
            Task {
                defer { importingPhoto = false }
                let picked: Data? = await { () async -> Data? in
                    do {
                    // File transfer with on-disk size check, like
                    // the icon path: a huge photo must hit the
                    // size popup, not jetsam as unbounded Data.
                    guard let file = try await item.loadTransferable(
                        type: WalletPickedPhotoFile.self)
                    else { throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.error.photo_read_failed", comment: "")) }
                    defer { try? FileManager.default.removeItem(at: file.url) }
                    let handle = try FileHandle(forReadingFrom: file.url)
                    defer { try? handle.close() }
                    var data = Data()
                    while data.count <= WalletPickedPhotoFile.maxBytes {
                        guard let chunk = try handle.read(
                            upToCount: WalletPickedPhotoFile.maxBytes + 1 - data.count),
                            !chunk.isEmpty
                        else { break }
                        data.append(chunk)
                    }
                    guard data.count <= WalletPickedPhotoFile.maxBytes else {
                        throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.error.photo_too_large", comment: ""))
                    }
                    return data
                    } catch {
                        mirrorFailure(walletMessage(error))
                        return nil
                    }
                }()
                if let picked, model.canEdit, !model.busy {
                    cropSource = CropSource(data: picked)
                }
                photo = nil
            }
        }
    }

    private var verifiedCount: Int {
        model.results.values.filter {
            if case .verified = $0 { return true }
            return false
        }.count
    }

    private var outcomeTitle: String {
        if !model.pending.isEmpty { return verifiedCount == 0 ? "应用失败" : "部分卡片应用失败" }
        return verifiedCount == model.items.count ? "应用成功" : "未确认真机写入"
    }

    private var outcomeMessage: String {
        if let first = model.pending.first, case .failure(let reason) = model.results[first.id] {
            return "已校验 \(verifiedCount) 张，未完成 \(model.pending.count) 张。\n\(first.card.displayName) · \(reason)"
        }
        if verifiedCount != model.items.count { return "收到非真机回执，请检查逐卡结果。" }
        return "已完成 \(verifiedCount) 张卡片的写入与校验。请重新打开 Wallet 查看。"
    }

    private var proposalTitle: String {
        if case .restore = model.draft { return "将恢复的原图" }
        return "新卡面预览"
    }

    private var actions: some View {
        Section {
            PhotosPicker(selection: $photo, matching: .images) {
                Label("从照片选择图片", systemImage: "photo.on.rectangle")
            }
            .accessibilityIdentifier("wallet.import")
            if let original = model.original {
                Button {
                    Task { await model.prepareRestore() }
                } label: {
                    Label("预览原图并准备恢复", systemImage: "arrow.uturn.backward")
                }
                .accessibilityIdentifier("wallet.prepareRestore")
                Text("原始备份 · \(original.createdAt.formatted())").font(.footnote).foregroundStyle(.secondary)
            }
            if model.draft != nil {
                Button("撤销更改", role: .destructive) { model.discard() }
                    .accessibilityIdentifier("wallet.discard")
            }
        }
    }

    private var results: some View {
        Section {
            ForEach(model.items) { item in
                if let result = model.results[item.id] {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("\(item.card.displayName) · \(String(item.id.suffix(6)))").font(.headline)
                        switch result {
                        case .verified(let message):
                            Label(message, systemImage: "checkmark.circle.fill").foregroundStyle(StatusTone.positive.foregroundColor)
                            Text("请重新打开 Wallet 查看。").font(.footnote)
                        case .failure(let reason):
                            Label("应用失败", systemImage: "exclamationmark.circle.fill").foregroundStyle(StatusTone.critical.foregroundColor)
                            Text(reason).font(.footnote)
                        case .nonDevice:
                            Text("非真机回执，未确认设备卡面。")
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("wallet.result.\(item.id)")
                }
            }
        } header: {
            Text("应用结果")
        } footer: {
            if !model.pending.isEmpty {
                Text("重试仅处理未完成的 \(model.pending.count) 张卡片。放弃不会撤销已完成的更改。")
            }
        }
    }

    private var history: some View {
        Section("备份与历史") {
            if let error = model.historyError { Text("读取备份失败。\(error)") }
            if model.history.isEmpty && model.historyError == nil { Text("暂无备份").foregroundStyle(.secondary) }
            ForEach(model.history) { backup in
                DisclosureGroup {
                    ForEach(backup.artworkEntries, id: \.target) { entry in
                        VStack(alignment: .leading) {
                            Text(entry.target)
                            Text("\(ByteFormatter.format(entry.size)) · \(HashFormatter.short(entry.sha256))")
                                .font(.caption.monospaced()).foregroundStyle(.secondary)
                        }
                    }
                } label: {
                    VStack(alignment: .leading) {
                        Text(backup.pinnedOriginal ? "原始备份" : title(backup.direction))
                        Text(backup.createdAt.formatted()).font(.caption).foregroundStyle(.secondary)
                    }
                }
                .accessibilityIdentifier("wallet.history.\(backup.id)")
            }
        }
    }

    private func title(_ direction: VersionDirection) -> String {
        switch direction {
        case .preWriteBackup: "写入前备份"
        case .postWriteCommit: "写入后版本"
        case .preRestoreBackup: "恢复前备份"
        case .restoreCommit: "恢复后版本"
        case .recoveryCommit: "事务恢复版本"
        case .manualResolution: "手动恢复版本"
        }
    }

    private func artwork(_ data: Data, title: String, id: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).font(.subheadline.weight(.medium))
            if let image = UIImage(data: data) {
                Image(uiImage: image)
                    .resizable().scaledToFit()
                    .frame(maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .accessibilityLabel(title)
                    .accessibilityIdentifier("wallet.\(id)")
            } else {
                Label("wallet.face.cannot_preview", systemImage: "creditcard.trianglebadge.exclamationmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
                    .background(
                        Color.secondary.opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                    )
                    .accessibilityIdentifier("wallet.\(id).unavailable")
            }
        }
        .frame(maxWidth: .infinity)
    }
}


/// Photo pick landed as a file with the size limit checked on
/// disk before bytes are read (stage 13, mirrors icon import).
private struct WalletPickedPhotoFile: Transferable {
    let url: URL
    static let maxBytes = 32 * 1024 * 1024

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(contentType: .image) { file in
            SentTransferredFile(file.url)
        } importing: { received in
            guard let size = try FileManager.default.attributesOfItem(
                atPath: received.file.path)[.size] as? Int
            else { throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.error.photo_read_failed", comment: "")) }
            guard size <= maxBytes else {
                throw WalletError.imageDecodeFailed(NSLocalizedString("wallet.error.photo_too_large", comment: ""))
            }
            let copy = FileManager.default.temporaryDirectory
                .appendingPathComponent("osmium-wallet-\(UUID().uuidString)")
            do {
                try FileManager.default.copyItem(at: received.file, to: copy)
            } catch {
                try? FileManager.default.removeItem(at: copy)
                throw error
            }
            return WalletPickedPhotoFile(url: copy)
        }
    }
}
