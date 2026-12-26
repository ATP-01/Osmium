import SwiftUI

/// hex page: read-only by default, explicit edit, offset jump, byte/text search,
/// equal-length replacement and a pre-save review of the changed ranges.
public struct HexEditorPage: View {
    @Bindable private var model: HexEditorModel
    private let handle: EditorPageHandle

    @State private var jumpText = ""
    @State private var overwriteOffsetText = ""
    @State private var overwriteHex = ""
    @State private var overwriteLength = 1
    @State private var overwriteError: String?
    @State private var showReview = false
    @State private var reviewPlan: BytePatchPlan?

    private static let pageKey = "hex"

    public init(model: HexEditorModel, handle: EditorPageHandle) {
        self.model = model
        self.handle = handle
    }

    public var body: some View {
        List {
            if let failure = model.loadFailure {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.loadError")
                }
            }

            if let failure = model.controller.failureMessage {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.applyError")
                }
            }

            if let failure = model.refreshFailure {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.refreshError")
                }
            }

            if let success = model.controller.successMessage {
                Section {
                    Label(success, systemImage: "checkmark.seal.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("files.editor.applySuccess")
                }
            }

            Section("editor.hex.layout") {
                Picker("editor.hex.bytes_per_row", selection: Binding(
                    get: { model.bytesPerRow },
                    set: { model.setBytesPerRow($0) }
                )) {
                    ForEach(HexEditorModel.rowPresets, id: \.self) { preset in
                        Text("\(preset)").tag(preset)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("files.editor.hexRowPreset")

                Stepper(
                    value: Binding(
                        get: { model.bytesPerRow },
                        set: { model.setBytesPerRow($0) }
                    ),
                    in: HexEditorModel.minBytesPerRow...HexEditorModel.maxBytesPerRow
                ) {
                    Text(String(format: NSLocalizedString("editor.hex.bytes_per_row_value", comment: ""), model.bytesPerRow))
                }
                .accessibilityIdentifier("files.editor.hexRowStepper")

                Toggle("editor.hex.edit_mode", isOn: Binding(
                    get: { model.isEditingEnabled },
                    set: { newValue in
                        if newValue {
                            model.enableEditing()
                        } else {
                            Task { await model.disableEditing() }
                        }
                    }
                ))
                .disabled(model.controller.isApplying || model.controller.isDirty)
                .accessibilityIdentifier("files.editor.hexEditToggle")

                HStack {
                    TextField("editor.hex.jump.placeholder", text: $jumpText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("files.editor.hexJumpField")
                    Button("editor.hex.jump.go") { model.jump(toOffset: jumpText) }
                        .accessibilityIdentifier("files.editor.hexJumpGo")
                }

                if let message = model.jumpMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("files.editor.hexJumpMessage")
                }

                HStack {
                    Button("editor.hex.page.previous") { model.goToPage(model.pageIndex - 1) }
                        .disabled(model.pageIndex == 0)
                    Spacer()
                    Text(String(
                        format: NSLocalizedString("editor.hex.page.position", comment: ""),
                        model.pageIndex + 1,
                        model.pageCount
                    ))
                    .font(.caption.monospacedDigit())
                    Spacer()
                    Button("editor.hex.page.next") { model.goToPage(model.pageIndex + 1) }
                        .disabled(model.pageIndex + 1 >= model.pageCount)
                }
            }

            Section("editor.hex.search") {
                Picker("editor.hex.search.kind", selection: $model.searchIsHex) {
                    Text("editor.hex.search.hex").tag(true)
                    Text("editor.hex.search.text").tag(false)
                }
                .pickerStyle(.segmented)

                TextField("editor.hex.search.placeholder", text: $model.searchText)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("files.editor.hexSearchField")

                HStack {
                    Button("editor.hex.search.run") {
                        Task { await model.search(from: 0) }
                    }
                    .accessibilityIdentifier("files.editor.hexSearchRun")
                    Button("editor.hex.search.next") {
                        Task { await model.search(from: model.lastSearchOffset.map { $0 + 1 }) }
                    }
                    .disabled(model.lastSearchOffset == nil)
                    Spacer()
                    Button("editor.hex.search.reset") { model.resetSearch() }
                }

                if let message = model.searchMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if model.isEditingEnabled {
                Section("editor.hex.overwrite") {
                    TextField("editor.hex.overwrite.offset", text: $overwriteOffsetText)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("files.editor.hexOverwriteOffset")

                    Stepper(
                        value: $overwriteLength,
                        in: 1...HexEditorModel.maxBytesPerRow
                    ) {
                        Text(String(
                            format: NSLocalizedString("editor.hex.overwrite.length", comment: ""),
                            overwriteLength
                        ))
                    }

                    TextField("editor.hex.overwrite.bytes", text: $overwriteHex)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .font(.body.monospaced())
                        .accessibilityIdentifier("files.editor.hexOverwriteBytes")

                    Button("editor.hex.overwrite.stage") {
                        Task { await stage() }
                    }
                    .accessibilityIdentifier("files.editor.hexOverwriteStage")

                    if let overwriteError {
                        Text(overwriteError)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("files.editor.hexOverwriteError")
                    }

                    if let message = model.patchMessage {
                        Text(message)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(model.controller.isApplying)
            }

            Section {
                if model.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else if model.rows.isEmpty {
                    Text("editor.hex.empty")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.rows) { row in
                        HexRowView(row: row, bytesPerRow: model.bytesPerRow)
                    }
                }
            } header: {
                HStack {
                    Text("editor.hex.content")
                    Spacer()
                    Text(ByteFormatter.format(Int64(model.fileSize)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    if model.pendingEditCount > 0 {
                        Text(String(
                            format: NSLocalizedString("editor.hex.pending", comment: ""),
                            model.pendingEditCount
                        ))
                        .font(.caption)
                        .foregroundStyle(.orange)
                    }
                }
            }

            if model.pendingEditCount > 0 {
                Section {
                    Button("editor.hex.review") {
                        Task {
                            reviewPlan = await model.pendingPlan()
                            showReview = true
                        }
                    }
                    .accessibilityIdentifier("files.editor.hexReview")
                }
            }
        }
        .listStyle(.insetGrouped)
        .task {
            if model.session == nil && model.loadFailure == nil {
                await model.load()
            }
        }
        .onChange(of: model.controller.isDirty) { _, _ in syncHandle() }
        .onChange(of: model.controller.isApplying) { _, _ in syncHandle() }
        .onChange(of: model.pendingEditCount) { _, _ in syncHandle() }
        .onAppear { syncHandle() }
        .onDisappear {
            handle.unregister(pageKey: Self.pageKey)
        }
        .sheet(isPresented: $showReview) {
            HexReviewSheet(plan: reviewPlan)
        }
    }

    private func stage() async {
        guard let offset = BytePatch.parseOffset(overwriteOffsetText) else {
            overwriteError = String(
                format: NSLocalizedString("editor.hex.jump.invalid", comment: ""),
                overwriteOffsetText
            )
            return
        }
        let result = await model.stageOverwrite(
            offset: offset,
            hexInput: overwriteHex,
            byteCount: overwriteLength
        )
        overwriteError = result
        if result == nil { overwriteHex = "" }
    }

    private func syncHandle() {
        let model = model
        handle.register(
            pageKey: Self.pageKey,
            apply: { await model.apply() },
            discard: { await model.discard() },
            state: {
                (isDirty: model.controller.isDirty,
                 isApplying: model.controller.isApplying,
                 canApply: model.controller.canApply)
            }
        )
        handle.update(
            isDirty: model.controller.isDirty,
            isApplying: model.controller.isApplying,
            canApply: model.controller.canApply
        )
    }
}

struct HexRowView: View {
    let row: HexRow
    let bytesPerRow: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(String(format: "%08llX", row.offset))
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)

            HStack(spacing: 6) {
                Text(hexText)
                    .font(.caption.monospaced())
                    .foregroundStyle(row.isChanged ? .orange : .primary)
                Spacer(minLength: 6)
                Text(row.ascii)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
        }
        .frame(minHeight: 30, alignment: .leading)
        .accessibilityIdentifier("files.editor.hexRow.\(row.offset)")
    }

    private var hexText: String {
        var parts: [String] = []
        parts.reserveCapacity(row.bytes.count)
        for (index, byte) in row.bytes.enumerated() {
            let text = String(format: "%02X", byte)
            parts.append(index < row.changedMask.count && row.changedMask[index] ? "*" + text : text)
        }
        return parts.joined(separator: " ")
    }
}

struct HexReviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let plan: BytePatchPlan?

    var body: some View {
        NavigationStack {
            List {
                if let plan {
                    Section("editor.hex.review.summary") {
                        LabeledContent(
                            "editor.hex.review.bytes",
                            value: "\(plan.totalChangedBytes)"
                        )
                        LabeledContent(
                            "editor.hex.review.runs",
                            value: "\(plan.runs.count)"
                        )
                    }

                    Section("editor.hex.review.ranges") {
                        ForEach(Array(plan.runs.enumerated()), id: \.offset) { _, run in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(String(
                                    format: NSLocalizedString("editor.hex.review.range", comment: ""),
                                    run.offset,
                                    run.data.count
                                ))
                                .font(.caption.monospaced())
                                Text(run.data.map { String(format: "%02X", $0) }.joined(separator: " "))
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            .frame(minHeight: 32, alignment: .leading)
                        }
                    }
                } else {
                    Section {
                        Text("editor.hex.review.none")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("editor.hex.review.title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.close") { dismiss() }
                }
            }
        }
    }
}
