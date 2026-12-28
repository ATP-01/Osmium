import SwiftUI

/// Absolute-path browser for one privileged directory. Fresh presentation
/// built for system paths: the full path, the route that granted access and
/// the write state stay visible in the header, and creation always names
/// the directory it will land in.
public struct PrivilegedDirectoryView: View {
    private let router: AppRouter

    @State private var model: PrivilegedDirectoryModel
    @State private var creationKind: CreationKind?
    @State private var alertFailure: String?

    private enum CreationKind: String, Identifiable {
        case folder
        case textFile

        var id: String { rawValue }
    }

    public init(
        access: FileLocationAccess, path: String,
        allowsAssumedWritable: Bool, router: AppRouter
    ) {
        self.router = router
        self._model = State(
            initialValue: PrivilegedDirectoryModel(
                locationAccess: access, path: path,
                allowsAssumedWritable: allowsAssumedWritable)
        )
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                pathHeader

                if model.isLoading {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(model.loadStage == .listing
                            ? "files.privileged.loading.listing"
                            : "files.privileged.loading.acquiring")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityIdentifier("files.privileged.loading")
                }
                if let errorMessage = model.errorMessage {
                    errorCard(errorMessage)
                } else if model.entries.isEmpty && !model.isLoading {
                    emptyCard
                } else {
                    entryList
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .background(Color(.systemGroupedBackground))
        .accessibilityIdentifier("files.privileged.list")
        .navigationTitle(model.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if model.isLoading {
                    ProgressView()
                }
                Menu {
                    Button {
                        creationKind = .folder
                    } label: {
                        Label("files.action.new_folder", systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("files.privileged.newFolder")

                    Button {
                        creationKind = .textFile
                    } label: {
                        Label("files.action.new_text_file", systemImage: "doc.badge.plus")
                    }
                    .accessibilityIdentifier("files.privileged.newTextFile")
                } label: {
                    Label("common.create", systemImage: "plus")
                }
                // `readOnly` (a real denied attempt) does not
                // disable creation: conditions change, and
                // disabling would deadlock the directory out of
                // ever earning `verified`. Attempts fail with
                // the system's real error instead.
                .disabled(model.writeState == nil || model.errorMessage != nil || model.isLoading || alertFailure != nil)
                .accessibilityIdentifier("files.privileged.createMenu")
            }
        }
        .refreshable {
            await model.load()
        }
        // Load failure renders inline (errorCard) with the
        // localized presentation; mirroring it into a blocking
        // alert too was the 0.3.8 double-bombardment. Explicit
        // write failures still alert via the creation sheet.
        .failureAlert(message: $alertFailure)
        .task(id: model.path) {
            await model.load()
        }
        .sheet(item: $creationKind) { kind in
            PrivilegedCreationSheet(
                kind: kind == .folder ? .folder : .textFile,
                parentPath: model.path
            ) { name, content in
                switch kind {
                case .folder:
                    return await model.createFolder(named: name)
                case .textFile:
                    return await model.createTextFile(named: name, content: content)
                }
            }
        }
    }

    private var pathHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "lock.open.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.purple)
                    .accessibilityHidden(true)
                Text("files.privileged.header")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let routeName = model.routeName {
                    Text(routeName)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.purple)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.purple.opacity(0.12), in: Capsule())
                }
                if let writeState = model.writeState {
                    Text(LocalizedStringKey(writeState.labelKey))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(
                            writeState.showsWritableBadge ? Color.green : Color.secondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            (writeState.showsWritableBadge ? Color.green : Color.secondary)
                                .opacity(0.12),
                            in: Capsule()
                        )
                }
            }
            Text(model.path)
                .font(.footnote.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
            if model.writeState == .readOnly {
                Text("files.privileged.read_only_note")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private func errorCard(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("files.privileged.unavailable", systemImage: "lock.fill")
                .font(.headline)
                .foregroundStyle(.red)
            if let presentation = model.errorPresentation {
                Text(presentation.headline)
                    .font(.subheadline.weight(.medium))
                if !presentation.explanation.isEmpty {
                    Text(presentation.explanation)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                DisclosureGroup("files.error.technical_detail") {
                    Text(presentation.technicalDetail)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(
                            maxWidth: .infinity,
                            alignment: .leading)
                }
                .font(.footnote)
            } else {
                Text(message)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            // Bundle ID hint only on a global all-areas hard
            // refusal for a non-SystemGroup target (0.3.9):
            // a single directory failing while Home is green
            // must never prescribe reinstalling.
            if SystemAccessErrorPresentation.showsBundleIDHint(
                target: model.locationAccess,
                bannerState: PrivilegedProbeCache.shared
                    .bannerState(),
                currentFailureIsHardRefusal:
                    model.errorPresentation?.isHardRefusal == true) {
                Text("files.error.bundle_id_hint")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Button("files.locations.reprobe") {
                Task { await model.load() }
            }
            .buttonStyle(.bordered)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color.red.opacity(0.08),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
        .accessibilityIdentifier("files.privileged.error")
    }

    private var emptyCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "folder")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Text("files.empty.folder")
                .font(.headline)
            Text(model.path)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(
            Color(.secondarySystemGroupedBackground),
            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
        )
    }

    private var entryList: some View {
        VStack(spacing: 8) {
            ForEach(model.entries) { entry in
                entryRow(entry)
            }
        }
    }

    private func entryRow(_ entry: PrivilegedEntry) -> some View {
        Button {
            open(entry)
        } label: {
            HStack(spacing: 12) {
                Image(systemName: entry.isDirectory ? "folder.fill" : fileSystemImage(entry))
                    .font(.body.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(width: 38, height: 38)
                    .background(
                        entry.isDirectory ? Color.purple : Color.indigo,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.name)
                        .font(.body.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(entrySubtitle(entry))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 0)

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(.secondarySystemGroupedBackground),
                in: RoundedRectangle(cornerRadius: 14, style: .continuous)
            )
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("files.privileged.row.\(entry.name)")
    }

    private func entrySubtitle(_ entry: PrivilegedEntry) -> String {
        let modified = entry.modifiedAt.formatted(
            date: .abbreviated,
            time: .shortened
        )
        if entry.isDirectory {
            return modified
        }
        return "\(ByteFormatter.format(entry.bytes)) · \(modified)"
    }

    private func fileSystemImage(_ entry: PrivilegedEntry) -> String {
        let item = FileItem(
            name: entry.name,
            relativePath: entry.name,
            url: URL(fileURLWithPath: entry.absolutePath),
            isDirectory: false,
            size: entry.bytes,
            modifiedAt: entry.modifiedAt
        )
        return item.systemImage
    }

    private func open(_ entry: PrivilegedEntry) {
        if entry.isDirectory {
            router.push(
                .privilegedDirectory(
                    access: model.locationAccess,
                    path: entry.absolutePath,
                    allowsAssumedWritable:
                        model.allowsAssumedWritable),
                in: .home
            )
        } else {
            router.openFile(atPath: entry.absolutePath, in: .home)
        }
    }
}

/// Creation sheet for privileged directories. The absolute parent path is
/// the first thing on screen, so "new folder" can never be a guess about
/// where it will be created.
private struct PrivilegedCreationSheet: View {
    enum Kind {
        case folder
        case textFile
    }

    @Environment(\.dismiss) private var dismiss

    let kind: Kind
    let parentPath: String
    let onCreate: @MainActor (_ name: String, _ content: String) async -> String?

    @State private var name = ""
    @State private var content = ""
    @State private var errorMessage: String?
    @State private var alertFailure: String?
    @State private var isCreating = false

    var body: some View {
        NavigationStack {
            Form {
                Section("files.sheet.location") {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("files.privileged.create_in")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(parentPath)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                    TextField(
                        LocalizedStringKey(
                            kind == .folder
                                ? "files.create_folder.placeholder"
                                : "files.create_file.placeholder"
                        ),
                        text: $name
                    )
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .accessibilityIdentifier("files.privileged.create.nameField")
                }

                if kind == .textFile {
                    Section("files.create_file.initial_content") {
                        TextEditor(text: $content)
                            .font(.body.monospaced())
                            .frame(minHeight: 140)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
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
            .navigationTitle(
                LocalizedStringKey(
                    kind == .folder
                        ? "files.action.new_folder"
                        : "files.action.new_text_file"
                )
            )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        dismiss()
                    }
                    .disabled(isCreating || alertFailure != nil)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("common.create") {
                        Task { await submit() }
                    }
                    .fontWeight(.semibold)
                    .disabled(
                        isCreating || alertFailure != nil
                            || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                    .accessibilityIdentifier("files.privileged.create.confirmButton")
                }
            }
            .interactiveDismissDisabled(isCreating || alertFailure != nil)
            .failureAlert(message: $alertFailure)
        }
    }

    private func submit() async {
        // Stage 30: two taps can queue two submit tasks before
        // the button disables; the second must not re-create.
        guard !isCreating else { return }
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }
        if let error = await onCreate(name, content) {
            errorMessage = error
            alertFailure = error
        } else {
            dismiss()
        }
    }
}
