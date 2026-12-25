import SwiftUI

/// text page: line-numbered source, find/replace, undo-friendly editing and an explicit
/// Apply that commits through the transactional document writer.
public struct TextEditorPage: View {
    private static let pageKey = "text"

    private let model: TextEditorModel
    private let handle: EditorPageHandle

    @State private var findQuery = ""
    @State private var replaceQuery = ""
    @State private var showFind = false
    @State private var matchCount = 0
    @State private var searchMessage: String?

    public init(model: TextEditorModel, handle: EditorPageHandle) {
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

            if let readOnlyReason = model.readOnlyReason {
                Section {
                    Label(readOnlyReason, systemImage: "lock.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("files.editor.readOnlyReason")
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

            if let success = model.controller.successMessage {
                Section {
                    Label(success, systemImage: "checkmark.seal.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("files.editor.applySuccess")
                }
            }

            if showFind {
                Section("editor.text.find") {
                    TextField("editor.text.find.placeholder", text: $findQuery)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.editor.findField")
                        .onChange(of: findQuery) { _, _ in recountMatches() }

                    TextField("editor.text.replace.placeholder", text: $replaceQuery)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.editor.replaceField")

                    HStack {
                        Button("editor.text.find.next") { findNext() }
                            .disabled(findQuery.isEmpty)
                            .accessibilityIdentifier("files.editor.findNext")
                        Spacer()
                        Text(String(format: NSLocalizedString("editor.text.find.matches", comment: ""), matchCount))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    Button("editor.text.replace.all") { replaceAll() }
                        .disabled(findQuery.isEmpty || model.isReadOnly || model.controller.isApplying)
                        .accessibilityIdentifier("files.editor.replaceAll")

                    if let searchMessage {
                        Text(searchMessage)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section {
                if model.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else {
                    NumberedCodeEditor(
                        text: Binding(
                            get: { model.draftText },
                            set: { model.setDraft($0) }
                        ),
                        isEditable: !model.isReadOnly && !model.controller.isApplying,
                        onTextChange: { _ in }
                    )
                    .frame(minHeight: 320)
                    .accessibilityIdentifier("files.editor.textView")
                }
            } header: {
                HStack {
                    Text("files.editor.content")
                    Spacer()
                    if model.controller.isDirty {
                        Text("files.editor.unsaved")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            } footer: {
                HStack(spacing: 8) {
                    Text("\(model.encodingDescription) · \(model.lineEndingDescription)")
                    Spacer()
                    Text(ByteFormatter.format(Int64(model.byteCount)))
                        .monospacedDigit()
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }

            Section("files.editor.details") {
                Button {
                    showFind.toggle()
                } label: {
                    ModuleRow(
                        "editor.text.find",
                        systemImage: "magnifyingglass",
                        tint: .accentColor
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("files.editor.toggleFind")
            }
        }
        .listStyle(.insetGrouped)
        .task {
            if model.document == nil && model.loadFailure == nil {
                await model.load()
            }
        }
        .onChange(of: model.controller.isDirty) { _, _ in syncHandle() }
        .onChange(of: model.controller.isApplying) { _, _ in syncHandle() }
        .onAppear { syncHandle() }
        .onDisappear { handle.unregister(pageKey: Self.pageKey) }
    }

    private func syncHandle() {
        handle.register(
            pageKey: Self.pageKey,
            apply: { await model.apply() },
            discard: { await model.discard() }
        )
        handle.update(
            isDirty: model.controller.isDirty,
            isApplying: model.controller.isApplying,
            canApply: model.controller.canApply && !model.isReadOnly
        )
    }

    // MARK: - Find / replace on the real draft

    private func recountMatches() {
        guard !findQuery.isEmpty else {
            matchCount = 0
            searchMessage = nil
            return
        }
        matchCount = model.draftText.components(separatedBy: findQuery).count - 1
        searchMessage = nil
    }

    private func findNext() {
        guard !findQuery.isEmpty else { return }
        let found = (model.draftText as NSString).range(of: findQuery)
        guard found.location != NSNotFound else {
            searchMessage = NSLocalizedString("editor.text.find.none", comment: "")
            return
        }
        let index = TextLineIndex(text: model.draftText)
        searchMessage = String(
            format: NSLocalizedString("editor.text.find.at", comment: ""),
            index.lineNumber(containingUTF16Offset: found.location) + 1
        )
    }

    private func replaceAll() {
        guard !findQuery.isEmpty, !model.isReadOnly, !model.controller.isApplying else { return }
        let replacedCount = matchCount
        let replaced = model.draftText.replacingOccurrences(of: findQuery, with: replaceQuery)
        guard replaced != model.draftText else {
            searchMessage = NSLocalizedString("editor.text.find.none", comment: "")
            return
        }
        model.setDraft(replaced)
        searchMessage = String(
            format: NSLocalizedString("editor.text.replace.done", comment: ""),
            replacedCount
        )
        recountMatches()
    }
}
