import SwiftUI
import UIKit

public struct NewTextFileSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let parentDisplayPath: String
    private let onCreate: @MainActor (_ fileName: String, _ content: String) async -> String?

    @State private var fileName = ""
    @State private var content = ""
    @State private var errorMessage: String?
    @State private var alertFailure: String?
    @State private var isCreating = false

    public init(
        parentDisplayPath: String,
        onCreate: @escaping @MainActor (_ fileName: String, _ content: String) async -> String?
    ) {
        self.parentDisplayPath = parentDisplayPath
        self.onCreate = onCreate
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("files.sheet.location") {
                    LabeledContent("files.sheet.directory", value: parentDisplayPath)
                    TextField("files.create_file.placeholder", text: $fileName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.createFile.nameField")
                }

                Section("files.create_file.initial_content") {
                    TextEditor(text: $content)
                        .font(.body.monospaced())
                        .frame(minHeight: 140)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.createFile.contentField")
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("files.action.new_text_file")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isCreating || alertFailure != nil)
            .failureAlert(message: $alertFailure)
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
                    .disabled(isCreating || alertFailure != nil || fileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("files.createFile.confirmButton")
                }
            }
        }
    }

    private func submit() async {
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        if let error = await onCreate(fileName, content) {
            errorMessage = error
            alertFailure = error
        } else {
            dismiss()
        }
    }
}

public struct NewFolderSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let parentDisplayPath: String
    private let onCreate: @MainActor (_ folderName: String) async -> String?

    @State private var folderName = ""
    @State private var errorMessage: String?
    @State private var alertFailure: String?
    @State private var isCreating = false

    public init(
        parentDisplayPath: String,
        onCreate: @escaping @MainActor (_ folderName: String) async -> String?
    ) {
        self.parentDisplayPath = parentDisplayPath
        self.onCreate = onCreate
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("files.sheet.location") {
                    LabeledContent("files.sheet.directory", value: parentDisplayPath)
                    TextField("files.create_folder.placeholder", text: $folderName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.createFolder.nameField")
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("files.action.new_folder")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isCreating || alertFailure != nil)
            .failureAlert(message: $alertFailure)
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
                    .disabled(isCreating || alertFailure != nil || folderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("files.createFolder.confirmButton")
                }
            }
        }
    }

    private func submit() async {
        isCreating = true
        errorMessage = nil
        defer { isCreating = false }

        if let error = await onCreate(folderName) {
            errorMessage = error
            alertFailure = error
        } else {
            dismiss()
        }
    }
}

public struct RenameItemSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let currentName: String
    private let onRename: @MainActor (_ newName: String) async -> String?

    @State private var newName: String
    @State private var errorMessage: String?
    @State private var alertFailure: String?
    @State private var isSaving = false

    public init(
        currentName: String,
        onRename: @escaping @MainActor (_ newName: String) async -> String?
    ) {
        self.currentName = currentName
        self._newName = State(initialValue: currentName)
        self.onRename = onRename
    }

    public var body: some View {
        NavigationStack {
            Form {
                Section("files.rename.section") {
                    TextField("files.rename.placeholder", text: $newName)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("files.rename.nameField")
                }

                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("files.action.rename")
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isSaving || alertFailure != nil)
            .failureAlert(message: $alertFailure)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        dismiss()
                    }
                    .disabled(isSaving || alertFailure != nil)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button("common.save") {
                        Task { await submit() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isSaving || alertFailure != nil || newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("files.rename.confirmButton")
                }
            }
        }
    }

    private func submit() async {
        isSaving = true
        errorMessage = nil
        defer { isSaving = false }

        if let error = await onRename(newName) {
            errorMessage = error
            alertFailure = error
        } else {
            dismiss()
        }
    }
}

public struct FileDestinationPickerSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let operation: FileTransferOperation
    private let itemCount: Int
    private let currentDirectory: String
    private let service: any FileManagerServiceProtocol
    private let onConfirm: @MainActor (_ destinationRelativePath: String) async -> String?

    @State private var directories: [FileItem] = []
    @State private var selectedDestination: String
    @State private var errorMessage: String?
    @State private var alertFailure: String?
    @State private var loadErrorMessage: String?
    @State private var isProcessing = false

    public init(
        operation: FileTransferOperation,
        itemCount: Int,
        currentDirectory: String,
        service: any FileManagerServiceProtocol,
        onConfirm: @escaping @MainActor (_ destinationRelativePath: String) async -> String?
    ) {
        self.operation = operation
        self.itemCount = itemCount
        self.currentDirectory = currentDirectory
        self.service = service
        // Moving into the current directory always fails, so a move starts
        // from the parent directory; copying in place stays available.
        self._selectedDestination = State(
            initialValue: operation == .move
                ? Self.parentDirectory(of: currentDirectory)
                : currentDirectory
        )
        self.onConfirm = onConfirm
    }

    private var titleKey: LocalizedStringKey {
        operation == .copy ? "files.action.copy_to" : "files.action.move_to"
    }

    private var confirmKey: LocalizedStringKey {
        operation == .copy ? "files.action.copy" : "files.action.move"
    }

    private var isSameDirectoryMove: Bool {
        operation == .move && selectedDestination == currentDirectory
    }

    private static func parentDirectory(of relativePath: String) -> String {
        let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let components = trimmed.split(separator: "/").map(String.init)
        return components.dropLast().joined(separator: "/")
    }

    public var body: some View {
        NavigationStack {
            List {
                if let errorMessage {
                    Section("common.error") {
                        Text(errorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                    }
                }

                if let loadErrorMessage {
                    Section("common.error") {
                        Text(loadErrorMessage)
                            .font(.subheadline)
                            .foregroundStyle(.red)
                        Button("common.retry") {
                            Task { await loadDirectories() }
                        }
                        .accessibilityIdentifier("files.transfer.retryLoad")
                    }
                }

                Section {
                    destinationRow(title: "Documents", relativePath: "")
                    ForEach(directories) { folder in
                        destinationRow(
                            title: "Documents/\(folder.relativePath)",
                            relativePath: folder.relativePath
                        )
                    }
                } header: {
                    Text(
                        String(
                            format: NSLocalizedString("files.transfer.choose_destination", comment: ""),
                            itemCount
                        )
                    )
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle(titleKey)
            .navigationBarTitleDisplayMode(.inline)
            .interactiveDismissDisabled(isProcessing || alertFailure != nil)
            .failureAlert(message: $alertFailure)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("common.cancel") {
                        dismiss()
                    }
                    .disabled(isProcessing || alertFailure != nil)
                }

                ToolbarItem(placement: .confirmationAction) {
                    Button(confirmKey) {
                        Task { await submit() }
                    }
                    .fontWeight(.semibold)
                    .disabled(isProcessing || alertFailure != nil || isSameDirectoryMove)
                }
            }
            .task {
                await loadDirectories()
            }
        }
    }

    private func loadDirectories() async {
        loadErrorMessage = nil
        do {
            directories = try await service.listAllDirectories()
            loadErrorMessage = nil
        } catch {
            directories = []
            loadErrorMessage = error.localizedDescription
            alertFailure = error.localizedDescription
        }
    }

    private func destinationRow(title: String, relativePath: String) -> some View {
        Button {
            selectedDestination = relativePath
        } label: {
            HStack(spacing: 10) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(.blue)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
                if selectedDestination == relativePath {
                    Image(systemName: "checkmark")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func submit() async {
        isProcessing = true
        errorMessage = nil
        defer { isProcessing = false }

        if let error = await onConfirm(selectedDestination) {
            errorMessage = error
            alertFailure = error
        } else {
            dismiss()
        }
    }
}

public struct ActivityShareSheet: UIViewControllerRepresentable {
    private let items: [URL]

    public init(items: [URL]) {
        self.items = items
    }

    public func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: items, applicationActivities: nil)
        return controller
    }

    public func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
