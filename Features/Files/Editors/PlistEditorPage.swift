import SwiftUI

/// property-list page: typed tree editing, recursive search, and a format-preserving
/// Apply that goes through `DocumentCodec.savePlist`.
public struct PlistEditorPage: View {
    @Bindable private var model: PlistEditorModel
    private let handle: EditorPageHandle

    @State private var editingRow: PlistTreeRow?
    @State private var addingParentPath: [PlistPathSegment]?
    @State private var renamingRow: PlistTreeRow?
    @State private var draftError: String?

    private static let pageKey = "plist"

    public init(model: PlistEditorModel, handle: EditorPageHandle) {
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

            if let failure = model.lastEditFailure {
                Section("common.error") {
                    Text(failure)
                        .font(.subheadline)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.plistEditError")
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

            Section("editor.plist.search") {
                TextField("editor.plist.search.placeholder", text: $model.searchQuery)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("files.editor.plistSearchField")

                HStack {
                    Button("editor.plist.search.run") { model.runSearch() }
                        .disabled(model.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .accessibilityIdentifier("files.editor.plistSearchRun")
                    Spacer()
                    if !model.searchQuery.isEmpty {
                        Button("editor.plist.search.clear") { model.clearSearch() }
                    }
                }

                if let message = model.searchMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            if let result = model.searchResult, !result.matches.isEmpty {
                Section("editor.plist.search.results") {
                    ForEach(Array(result.matches.enumerated()), id: \.offset) { _, match in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(match.fullPath.map(\.displayString).joined(separator: " › "))
                                .font(.caption.monospaced())
                            Text(Self.describe(match.value))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                        .frame(minHeight: 32, alignment: .leading)
                    }
                }
            }

            Section {
                if model.isLoading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 160)
                } else if model.rows.isEmpty {
                    Text("editor.plist.tree.unavailable")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.rows) { row in
                        PlistRowView(
                            row: row,
                            canEdit: model.canEdit && !model.controller.isApplying,
                            onToggleBoolean: { path, current in
                                model.toggleBoolean(at: path, current: current)
                            },
                            onEdit: { editingRow = $0 },
                            onRename: { renamingRow = $0 },
                            onRemove: { model.remove(at: $0) },
                            onAddChild: { addingParentPath = $0 }
                        )
                    }
                }
            } header: {
                HStack {
                    Text("editor.plist.tree")
                    Spacer()
                    Text(model.formatName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if model.controller.isDirty {
                        Text("files.editor.unsaved")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .task {
            if model.snapshot == nil && model.loadFailure == nil {
                await model.load()
            }
        }
        .onChange(of: model.controller.isDirty) { _, _ in syncHandle() }
        .onChange(of: model.controller.isApplying) { _, _ in syncHandle() }
        .onAppear { syncHandle() }
        .onDisappear { handle.unregister(pageKey: Self.pageKey) }
        .sheet(item: $editingRow) { row in
            PlistValueSheet(
                title: row.displayKey,
                initial: PlistValueDraft(existing: row.value)
            ) { draft in
                do {
                    let value = try draft.makeValue()
                    model.setValue(value, at: row.path)
                    return model.lastEditFailure
                } catch {
                    return editorErrorText(error)
                }
            }
        }
        .sheet(item: $renamingRow) { row in
            PlistRenameSheet(
                currentKey: row.displayKey,
                isArrayIndex: { if case .index = row.key { return true } else { return false } }()
            ) { newKey in
                guard case .key(let oldKey) = row.key else {
                    return NSLocalizedString("editor.plist.rename.not_a_key", comment: "")
                }
                let parent = Array(row.path.dropLast())
                guard newKey != oldKey else { return nil }
                if Self.dictionaryHasKey(parent: parent, key: newKey, rows: model.rows) {
                    return String(
                        format: NSLocalizedString("editor.plist.rename.duplicate", comment: ""),
                        newKey
                    )
                }
                model.renameKey(parentPath: parent, oldKey: oldKey, newKey: newKey)
                return model.lastEditFailure
            }
        }
        .sheet(isPresented: Binding(
            get: { addingParentPath != nil },
            set: { if !$0 { addingParentPath = nil } }
        )) {
            PlistAddChildSheet() { key, draft in
                guard let parent = addingParentPath else { return nil }
                do {
                    let value = try draft.makeValue()
                    guard let root = model.draftRoot else {
                        return NSLocalizedString("editor.plist.add.no_parent", comment: "")
                    }
                    switch Self.containerKind(of: parent, in: root) {
                    case .array:
                        model.appendArrayItem(parentPath: parent, value: value)
                    case .dictionary:
                        model.addDictionaryChild(parentPath: parent, key: key, value: value)
                    case nil:
                        return NSLocalizedString("editor.plist.add.no_parent", comment: "")
                    }
                    return model.lastEditFailure
                } catch {
                    return editorErrorText(error)
                }
            }
        }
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
                 canApply: model.controller.canApply && model.canEdit)
            }
        )
        handle.update(
            isDirty: model.controller.isDirty,
            isApplying: model.controller.isApplying,
            canApply: model.controller.canApply && model.canEdit
        )
    }

    static func describe(_ value: PlistValue) -> String {
        switch value {
        case .string(let text):
            return DocumentCodec.boundedStringPreview(text)
        case .integer(let integer):
            return String(integer)
        case .unsignedInteger(let unsigned):
            return String(unsigned)
        case .real(let double):
            return String(double)
        case .boolean(let flag):
            return flag ? "true" : "false"
        case .date(let date):
            return DocumentCodec.formatPlistDate(date)
        case .data(let data):
            let hex = data.prefix(24).map { String(format: "%02x", $0) }.joined()
            return data.count > 24 ? "<\(data.count) bytes> \(hex)…" : "<\(data.count) bytes> \(hex)"
        case .array(let items):
            return "[\(items.count)]"
        case .dictionary(let dict):
            return "{\(dict.count)}"
        case .keyedArchiveUID(let uid):
            return uid.debugSummary
        }
    }

    private enum ContainerKind { case array, dictionary }

    private static func containerKind(of path: [PlistPathSegment], in root: PlistValue) -> ContainerKind? {
        var node = root
        for segment in path {
            switch (node, segment) {
            case (.dictionary(let dict), .key(let key)):
                guard let child = dict[key] else { return nil }
                node = child
            case (.array(let items), .index(let index)):
                guard index >= 0, index < items.count else { return nil }
                node = items[index]
            default:
                return nil
            }
        }
        switch node {
        case .array: return .array
        case .dictionary: return .dictionary
        default: return nil
        }
    }

    static func dictionaryHasKey(parent: [PlistPathSegment], key: String, rows: [PlistTreeRow]) -> Bool {
        rows.contains { row in
            row.path.count == parent.count + 1
                && Array(row.path.dropLast()) == parent
                && { if case .key(let existing) = row.key { return existing == key } else { return false } }()
        }
    }
}

struct PlistRowView: View {
    let row: PlistTreeRow
    let canEdit: Bool
    let onToggleBoolean: ([PlistPathSegment], Bool) -> Void
    let onEdit: (PlistTreeRow) -> Void
    let onRename: (PlistTreeRow) -> Void
    let onRemove: ([PlistPathSegment]) -> Void
    let onAddChild: ([PlistPathSegment]) -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(row.displayKey)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            if case .boolean(let flag) = row.value {
                Toggle(
                    row.displayKey,
                    isOn: Binding(get: { flag }, set: { _ in onToggleBoolean(row.path, flag) })
                )
                .labelsHidden()
                .disabled(!canEdit)
                .accessibilityIdentifier("files.editor.plistBool.\(row.pathText)")
            } else {
                Text(PlistEditorPage.describe(row.value))
                    .font(.caption.monospaced())
                    .lineLimit(2)
            }

            Spacer(minLength: 6)

            if row.isProtected {
                Image(systemName: "lock.fill")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .accessibilityLabel(Text("editor.plist.protected"))
            }

            if canEdit {
                Menu {
                    if !row.value.isContainer {
                        Button("editor.plist.action.edit") { onEdit(row) }
                    }
                    if case .key = row.key {
                        Button("editor.plist.action.rename") { onRename(row) }
                    }
                    if row.value.isContainer {
                        Button("editor.plist.action.add_child") { onAddChild(row.path) }
                    }
                    if !row.path.isEmpty {
                        Button("editor.plist.action.remove", role: .destructive) { onRemove(row.path) }
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .frame(minWidth: 28, minHeight: 28)
                }
                .accessibilityIdentifier("files.editor.plistMenu.\(row.pathText)")
            }
        }
        .padding(.leading, CGFloat(row.depth) * 12)
        .frame(minHeight: 32)
    }
}

public struct PlistValueSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let title: String
    private let initial: PlistValueDraft
    private let onCommit: (PlistValueDraft) -> String?

    @State private var draft: PlistValueDraft
    @State private var errorMessage: String?

    public init(title: String, initial: PlistValueDraft, onCommit: @escaping (PlistValueDraft) -> String?) {
        self.title = title
        self.initial = initial
        self.onCommit = onCommit
        self._draft = State(initialValue: initial)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("editor.plist.value.kind") {
                    Picker("editor.plist.value.kind", selection: $draft.kind) {
                        ForEach(PlistValueDraftKind.allCases) { kind in
                            Text(LocalizedStringKey(kind.titleKey)).tag(kind)
                        }
                    }
                }

                Section("editor.plist.value.content") {
                    if draft.kind == .boolean {
                        Toggle("editor.plist.kind.boolean", isOn: $draft.booleanValue)
                    } else if draft.kind == .array || draft.kind == .dictionary {
                        Text("editor.plist.value.empty_container")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("editor.plist.value.placeholder", text: $draft.text, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .font(.body.monospaced())
                            .accessibilityIdentifier("files.editor.plistValueField")
                    }
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        if let error = onCommit(draft) {
                            errorMessage = error
                        } else {
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("files.editor.plistValueConfirm")
                }
            }
        }
    }
}

public struct PlistRenameSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let currentKey: String
    private let isArrayIndex: Bool
    private let onCommit: (String) -> String?

    @State private var newKey: String
    @State private var errorMessage: String?

    public init(currentKey: String, isArrayIndex: Bool, onCommit: @escaping (String) -> String?) {
        self.currentKey = currentKey
        self.isArrayIndex = isArrayIndex
        self.onCommit = onCommit
        self._newKey = State(initialValue: currentKey)
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("files.rename.section") {
                    TextField("files.rename.placeholder", text: $newKey)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(isArrayIndex)
                        .accessibilityIdentifier("files.editor.plistRenameField")
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("editor.plist.action.rename")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.done") {
                        if let error = onCommit(newKey.trimmingCharacters(in: .whitespacesAndNewlines)) {
                            errorMessage = error
                        } else {
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("files.editor.plistRenameConfirm")
                }
            }
        }
    }
}

public struct PlistAddChildSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let onCommit: (String, PlistValueDraft) -> String?

    @State private var key = ""
    @State private var draft = PlistValueDraft(kind: .string)
    @State private var errorMessage: String?

    public init(onCommit: @escaping (String, PlistValueDraft) -> String?) {
        self.onCommit = onCommit
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("editor.plist.add.key") {
                    TextField("editor.plist.add.key.placeholder", text: $key)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.editor.plistAddKeyField")
                }

                Section("editor.plist.value.kind") {
                    Picker("editor.plist.value.kind", selection: $draft.kind) {
                        ForEach(PlistValueDraftKind.allCases) { kind in
                            Text(LocalizedStringKey(kind.titleKey)).tag(kind)
                        }
                    }
                }

                Section("editor.plist.value.content") {
                    if draft.kind == .boolean {
                        Toggle("editor.plist.kind.boolean", isOn: $draft.booleanValue)
                    } else if draft.kind == .array || draft.kind == .dictionary {
                        Text("editor.plist.value.empty_container")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        TextField("editor.plist.value.placeholder", text: $draft.text, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .font(.body.monospaced())
                    }
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("editor.plist.action.add_child")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.create") {
                        if let error = onCommit(key.trimmingCharacters(in: .whitespacesAndNewlines), draft) {
                            errorMessage = error
                        } else {
                            dismiss()
                        }
                    }
                    .accessibilityIdentifier("files.editor.plistAddConfirm")
                }
            }
        }
    }
}
