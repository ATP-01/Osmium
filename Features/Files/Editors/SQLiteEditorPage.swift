import SwiftUI

/// SQLite page: read-only consistent snapshot with table/schema browsing, paged rows,
/// one read-only SQL statement and CSV export; editing is explicit and runs on a copy.
public struct SQLiteEditorPage: View {
    @Bindable private var model: SQLiteEditorModel
    private let handle: EditorPageHandle

    @State private var editingCell: SQLiteCellTarget?
    @State private var cellDraft = ""
    @State private var cellIsNull = false
    @State private var cellError: String?
    @State private var deleteTarget: SQLiteCellTarget?
    @State private var showExportShare = false

    private static let pageKey = "sqlite"

    public init(model: SQLiteEditorModel, handle: EditorPageHandle) {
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

            if let success = model.controller.successMessage {
                Section {
                    Label(success, systemImage: "checkmark.seal.fill")
                        .font(.footnote)
                        .foregroundStyle(.green)
                        .accessibilityIdentifier("files.editor.applySuccess")
                }
            }

            if !model.hasStableSourceState {
                Section {
                    Label("editor.sqlite.unstable_snapshot", systemImage: "exclamationmark.triangle.fill")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }

            Section("editor.sqlite.mode") {
                Toggle("editor.sqlite.edit_mode", isOn: Binding(
                    get: { model.isEditingEnabled },
                    set: { newValue in Task { await model.setEditing(newValue) } }
                ))
                .disabled(model.controller.isApplying || model.controller.isDirty)
                .accessibilityIdentifier("files.editor.sqliteEditToggle")

                LabeledContent("editor.sqlite.wal", value: model.copiedWAL ? "WAL" : "—")
            }

            Section("editor.sqlite.tables") {
                if model.isLoading {
                    ProgressView().frame(maxWidth: .infinity)
                } else if model.objects.isEmpty {
                    Text("editor.sqlite.no_tables")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.objects) { object in
                        Button {
                            Task { await model.selectTable(object.name) }
                        } label: {
                            ModuleRow(
                                LocalizedStringKey(object.name),
                                systemImage: object.kind == .view ? "eye" : "tablecells",
                                tint: model.selectedTable == object.name ? .accentColor : .secondary,
                                trailingText: object.rowCount.map { "\($0)" } ?? "—"
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("files.editor.sqliteTable.\(object.name)")
                    }
                }
            }

            if let object = model.selectedObject {
                Section("editor.sqlite.columns") {
                    ForEach(object.columns, id: \.self) { column in
                        Text(column)
                            .font(.caption.monospaced())
                    }
                    LabeledContent(
                        "editor.sqlite.rowid",
                        value: object.rowidAlias ?? NSLocalizedString("editor.sqlite.no_rowid", comment: "")
                    )
                }
            }

            if let result = model.rows {
                Section {
                    if result.rows.isEmpty {
                        Text("editor.sqlite.no_rows")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(result.rows.enumerated()), id: \.offset) { _, row in
                            SQLiteRowView(
                                row: row,
                                columns: result.columns,
                                table: model.selectedTable ?? "",
                                isEditable: model.isEditingEnabled && !model.controller.isApplying,
                                onEdit: { columnIndex, value in
                                    guard let table = model.selectedTable else { return }
                                    guard let rowid = row.rowid else {
                                        cellError = NSLocalizedString("editor.sqlite.no_rowid", comment: "")
                                        return
                                    }
                                    cellDraft = value.kind == .null ? "" : value.displayText
                                    cellIsNull = value.kind == .null
                                    editingCell = SQLiteCellTarget(
                                        table: table,
                                        rowid: rowid,
                                        column: result.columns[columnIndex],
                                        kind: value.kind
                                    )
                                },
                                onDelete: {
                                    guard let table = model.selectedTable, let rowid = row.rowid else {
                                        cellError = NSLocalizedString("editor.sqlite.no_rowid", comment: "")
                                        return
                                    }
                                    deleteTarget = SQLiteCellTarget(
                                        table: table,
                                        rowid: rowid,
                                        column: "",
                                        kind: .null
                                    )
                                }
                            )
                        }
                    }

                    HStack {
                        Button("editor.hex.page.previous") {
                            Task { await model.goToPage(model.pageIndex - 1) }
                        }
                        .disabled(model.pageIndex == 0)
                        Spacer()
                        Text(String(
                            format: NSLocalizedString("editor.sqlite.page.position", comment: ""),
                            model.pageIndex + 1,
                            model.pageCount
                        ))
                        .font(.caption.monospacedDigit())
                        Spacer()
                        Button("editor.hex.page.next") {
                            Task { await model.goToPage(model.pageIndex + 1) }
                        }
                        .disabled(model.pageIndex + 1 >= model.pageCount)
                    }
                } header: {
                    Text("editor.sqlite.rows")
                }
            }

            Section("editor.sqlite.schema") {
                Button("editor.sqlite.schema.load") {
                    Task { await model.loadSchema() }
                }
                .accessibilityIdentifier("files.editor.sqliteSchemaLoad")

                if !model.schemaRows.isEmpty {
                    ForEach(Array(model.schemaRows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(row.values.enumerated()), id: \.offset) { index, value in
                                let name = index < model.schemaColumns.count ? model.schemaColumns[index] : "?"
                                Text("\(name): \(value.displayText)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                        }
                        .frame(minHeight: 32, alignment: .leading)
                    }
                }
            }

            Section("editor.sqlite.sql") {
                TextField("editor.sqlite.sql.placeholder", text: $model.sqlText, axis: .vertical)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .font(.body.monospaced())
                    .accessibilityIdentifier("files.editor.sqliteSQLField")

                HStack {
                    Button("editor.sqlite.sql.run_readonly") {
                        Task { await model.runReadOnlySQL() }
                    }
                    .accessibilityIdentifier("files.editor.sqliteRunReadOnly")

                    Spacer()

                    Button("editor.sqlite.sql.run_write") {
                        Task { await model.runWriteSQL() }
                    }
                    .disabled(!model.isEditingEnabled)
                    .accessibilityIdentifier("files.editor.sqliteRunWrite")
                }

                if let error = model.sqlError {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(.red)
                        .accessibilityIdentifier("files.editor.sqliteSQLError")
                }

                if let message = model.operationMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let result = model.sqlResult {
                    ForEach(Array(result.rows.prefix(50).enumerated()), id: \.offset) { _, row in
                        Text(row.values.map(\.displayText).joined(separator: " · "))
                            .font(.caption.monospaced())
                            .lineLimit(2)
                    }
                    if result.rows.count > 50 {
                        Text("editor.sqlite.sql.more_rows")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Section("editor.sqlite.export") {
                Button("editor.sqlite.export.table") {
                    Task { await model.exportCSV(forTable: model.selectedTable) }
                }
                .disabled(model.selectedTable == nil)
                .accessibilityIdentifier("files.editor.sqliteExportTable")

                Button("editor.sqlite.export.sql") {
                    Task { await model.exportCSV(forTable: nil) }
                }
                .accessibilityIdentifier("files.editor.sqliteExportSQL")

                if let message = model.exportMessage {
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                if let url = model.exportURL {
                    ShareLink(item: url) {
                        ModuleRow("files.action.share", systemImage: "square.and.arrow.up", tint: .blue)
                    }
                    Button("editor.sqlite.export.clean") {
                        model.cleanExport()
                    }
                    .accessibilityIdentifier("files.editor.sqliteExportClean")
                }
            }

            if let cellError {
                Section("common.error") {
                    Text(cellError)
                        .font(.subheadline)
                        .foregroundStyle(.red)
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
        .onAppear { syncHandle() }
        .onDisappear {
            handle.unregister(pageKey: Self.pageKey)
        }
        .sheet(item: $editingCell) { target in
            SQLiteCellSheet(
                target: target,
                text: $cellDraft,
                isNull: $cellIsNull
            ) { newText, isNull in
                Task {
                    let result = await model.updateCell(
                        table: target.table,
                        rowid: target.rowid,
                        column: target.column,
                        newText: isNull ? nil : newText,
                        previousKind: target.kind
                    )
                    cellError = result
                    if result == nil { editingCell = nil }
                }
            }
        }
        .confirmationDialog(
            "editor.sqlite.delete.title",
            isPresented: Binding(
                get: { deleteTarget != nil },
                set: { if !$0 { deleteTarget = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("common.delete", role: .destructive) {
                guard let target = deleteTarget else { return }
                deleteTarget = nil
                Task {
                    cellError = await model.deleteRow(table: target.table, rowid: target.rowid)
                }
            }
            Button("common.cancel", role: .cancel) { deleteTarget = nil }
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

struct SQLiteCellTarget: Identifiable, Hashable {
    let table: String
    let rowid: Int64
    let column: String
    let kind: SQLiteColumnKind

    var id: String { "\(table)#\(rowid)#\(column)" }
}

struct SQLiteRowView: View {
    let row: SQLiteRowRecord
    let columns: [String]
    let table: String
    let isEditable: Bool
    let onEdit: (Int, SQLiteCellValue) -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(row.values.enumerated()), id: \.offset) { index, value in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(index < columns.count ? columns[index] : "?")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 6)
                    Text(value.displayText)
                        .font(.caption.monospaced())
                        .lineLimit(2)
                        .multilineTextAlignment(.trailing)
                        .foregroundStyle(value.isEditableAsText ? .primary : .secondary)
                }
            }

            if isEditable {
                HStack(spacing: 12) {
                    if let rowid = row.rowid {
                        Text("rowid \(rowid)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.tertiary)
                    }
                    Spacer()
                    ForEach(Array(row.values.enumerated()), id: \.offset) { index, value in
                        if value.isEditableAsText {
                            Button {
                                onEdit(index, value)
                            } label: {
                                Text(
                                    String(
                                        format: NSLocalizedString("editor.sqlite.cell.edit_column", comment: ""),
                                        index < columns.count ? columns[index] : "?"
                                    )
                                )
                            }
                            .font(.caption)
                        }
                    }
                    Button("editor.sqlite.row.delete", role: .destructive) { onDelete() }
                        .font(.caption)
                }
            }
        }
        .frame(minHeight: 44, alignment: .leading)
    }
}

struct SQLiteCellSheet: View {
    @Environment(\.dismiss) private var dismiss
    let target: SQLiteCellTarget
    @Binding var text: String
    @Binding var isNull: Bool
    let onCommit: (String, Bool) -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("editor.sqlite.cell.column") {
                    LabeledContent("editor.sqlite.cell.table", value: target.table)
                    LabeledContent("editor.sqlite.cell.rowid", value: "\(target.rowid)")
                    LabeledContent("editor.sqlite.cell.name", value: target.column)
                }

                Section("editor.sqlite.cell.value") {
                    Toggle("editor.sqlite.cell.null", isOn: $isNull)
                    if !isNull {
                        TextField("editor.sqlite.cell.placeholder", text: $text, axis: .vertical)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .font(.body.monospaced())
                            .accessibilityIdentifier("files.editor.sqliteCellField")
                    }
                }
            }
            .navigationTitle("editor.sqlite.cell.edit")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.save") { onCommit(text, isNull) }
                        .accessibilityIdentifier("files.editor.sqliteCellConfirm")
                }
            }
        }
    }
}
