import SwiftUI

/// JSON page: source editing plus a validated tree preview.
///
/// The tree is built by a strict parser that keeps member order, duplicate keys and number
/// literals, so formatting and any tree-derived output are lossless. A parse failure shows
/// the real offset, line and column; a duplicate key or an unsafe number is located in the
/// source instead of being silently collapsed.
public struct JSONEditorPage: View {
    private let model: JSONEditorModel
    private let handle: EditorPageHandle

    @State private var viewMode: JSONViewMode = .source
    @State private var showFormatError: String?

    private static let pageKey = "json"

    public init(model: JSONEditorModel, handle: EditorPageHandle) {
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

            Section {
                Picker("editor.json.view", selection: $viewMode) {
                    Text("editor.json.view.source").tag(JSONViewMode.source)
                    Text("editor.json.view.tree").tag(JSONViewMode.tree)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("files.editor.jsonViewMode")

                Button("editor.json.format") {
                    showFormatError = model.formatDraft()
                }
                .disabled(model.isReadOnly || model.controller.isApplying)
                .accessibilityIdentifier("files.editor.jsonFormat")

                if let showFormatError {
                    Text(showFormatError)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.jsonFormatError")
                }
            }

            if let parseError = model.parseErrorText {
                Section("editor.json.parse_error") {
                    Text(parseError)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.jsonParseError")
                }
            }

            if !model.issues.isEmpty {
                Section("editor.json.issues") {
                    ForEach(model.issues) { issue in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(LocalizedStringKey(issue.titleKey))
                                .font(.subheadline.weight(.medium))
                            Text("\(issue.path) · \(issue.detail)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                            Text(issue.location.displayText)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44, alignment: .leading)
                    }
                }
            }

            if viewMode == .source {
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
                    Text(ByteFormatter.format(Int64(model.byteCount)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    if model.treeRows.isEmpty {
                        Text("editor.json.tree.unavailable")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(model.treeRows) { row in
                            JSONTreeRowView(row: row)
                        }
                        if model.isTreeTruncated {
                            Text("editor.json.tree.truncated")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("editor.json.view.tree")
                }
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
        let model = model
        handle.register(
            pageKey: Self.pageKey,
            apply: { await model.apply() },
            discard: { await model.discard() },
            state: {
                (isDirty: model.controller.isDirty,
                 isApplying: model.controller.isApplying,
                 canApply: model.controller.canApply && !model.isReadOnly)
            }
        )
        handle.update(
            isDirty: model.controller.isDirty,
            isApplying: model.controller.isApplying,
            canApply: model.controller.canApply && !model.isReadOnly
        )
    }
}

public enum JSONViewMode: String, Hashable, Sendable {
    case source
    case tree
}

struct JSONTreeRowView: View {
    let row: JSONParser.TreeRow

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(row.key ?? "$")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            Text(row.node.typeName)
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer(minLength: 6)
            Text(row.node.summary)
                .font(.caption.monospaced())
                .foregroundStyle(row.hasIssue ? .orange : .primary)
                .lineLimit(2)
                .multilineTextAlignment(.trailing)
        }
        .padding(.leading, CGFloat(row.depth) * 12)
        .frame(minHeight: 28)
        .accessibilityIdentifier("files.editor.jsonRow.\(row.path)")
    }
}
