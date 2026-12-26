import Foundation
import Observation

@MainActor
@Observable
public final class FileBrowserViewModel {
    private let service: any FileManagerServiceProtocol
    private let onStorageChanged: @MainActor @Sendable () async -> Void

    public let directoryRelativePath: String

    public private(set) var items: [FileItem] = []
    public private(set) var isLoading = false
    public var errorMessage: String?
    /// True only when `errorMessage` came from a search-as-you-type
    /// reload: those stay inline (a popup dismisses the keyboard
    /// mid-typing), while delete/share/sort/write failures alert
    /// even with search text present.
    public private(set) var errorIsSearchReload = false
    public var statusMessage: String?

    public var searchText: String = ""
    public var searchScope: FileSearchScope = .currentFolder

    public var sortOption: FileSortOption
    public var sortAscending: Bool
    public var foldersFirst: Bool

    public var isSelecting: Bool = false
    public var selectedPaths: Set<String> = []

    /// Monotonic reload generation: only the latest reload may publish
    /// results, so a slow earlier search cannot overwrite a newer one.
    private var reloadGeneration = 0

    public init(
        directoryRelativePath: String,
        service: any FileManagerServiceProtocol,
        defaultSort: FileSortOption = .name,
        defaultAscending: Bool = true,
        defaultFoldersFirst: Bool = true,
        onStorageChanged: @escaping @MainActor @Sendable () async -> Void
    ) {
        self.directoryRelativePath = directoryRelativePath
        self.service = service
        self.sortOption = defaultSort
        self.sortAscending = defaultAscending
        self.foldersFirst = defaultFoldersFirst
        self.onStorageChanged = onStorageChanged
    }

    public var displayTitle: String {
        if directoryRelativePath.isEmpty {
            return "Documents"
        }
        return URL(fileURLWithPath: directoryRelativePath).lastPathComponent
    }

    public struct Breadcrumb: Identifiable, Hashable {
        public let id: String
        public let title: String
        public let relativePath: String
    }

    public var breadcrumbs: [Breadcrumb] {
        var result = [Breadcrumb(id: "__root__", title: "Documents", relativePath: "")]
        let trimmed = directoryRelativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !trimmed.isEmpty else { return result }
        var running = ""
        for segment in trimmed.split(separator: "/").map(String.init) {
            running = running.isEmpty ? segment : "\(running)/\(segment)"
            result.append(Breadcrumb(id: running, title: segment, relativePath: running))
        }
        return result
    }

    public var isSearching: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var selectedItems: [FileItem] {
        items.filter { selectedPaths.contains($0.relativePath) }
    }

    public func reload(suppressError: Bool = false, fromSearch: Bool = false) async {
        reloadGeneration += 1
        let generation = reloadGeneration
        // Clear the stale failure first so an identical repeat
        // failure is a value change the popup mirror can see.
        if !isSearching { errorMessage = nil; errorIsSearchReload = false }
        isLoading = true
        defer {
            if generation == reloadGeneration {
                isLoading = false
            }
        }

        do {
            let loaded: [FileItem]
            if isSearching {
                loaded = try await service.search(
                    query: searchText,
                    inDirectory: directoryRelativePath,
                    scope: searchScope,
                    sort: sortOption,
                    ascending: sortAscending,
                    foldersFirst: foldersFirst
                )
            } else {
                loaded = try await service.listDirectory(
                    relativePath: directoryRelativePath,
                    sort: sortOption,
                    ascending: sortAscending,
                    foldersFirst: foldersFirst
                )
            }
            guard generation == reloadGeneration else { return }
            items = loaded
            let validPaths = Set(items.map(\.relativePath))
            selectedPaths = selectedPaths.intersection(validPaths)
            errorMessage = nil
            errorIsSearchReload = false
        } catch is CancellationError {
            // Navigated away mid-reload: not a failure verdict.
            return
        } catch {
            guard generation == reloadGeneration else { return }
            // Suppressed when a preceding write failure is about to
            // be published: two popups, the first orphaned from the
            // inline error, help nobody.
            if !suppressError {
                errorMessage = error.localizedDescription
                errorIsSearchReload = fromSearch
            }
        }
    }

    public func toggleSelection(for path: String) {
        if selectedPaths.contains(path) {
            selectedPaths.remove(path)
        } else {
            selectedPaths.insert(path)
        }
    }

    public func toggleSelectAll() {
        if selectedPaths.count == items.count {
            selectedPaths.removeAll()
        } else {
            selectedPaths = Set(items.map(\.relativePath))
        }
    }

    public func exitSelectionMode() {
        isSelecting = false
        selectedPaths.removeAll()
    }

    public func createFolder(named name: String) async -> String? {
        do {
            _ = try await service.createDirectory(name: name, inDirectory: directoryRelativePath)
            statusMessage = nil
            await reload()
            await onStorageChanged()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func createTextFile(named name: String, content: String) async -> (result: FileSaveResult?, error: String?) {
        do {
            let saved = try await service.createTextFile(
                name: name,
                content: content,
                inDirectory: directoryRelativePath
            )
            statusMessage = nil
            await reload()
            await onStorageChanged()
            return (saved, nil)
        } catch {
            return (nil, error.localizedDescription)
        }
    }

    public func renameItem(at relativePath: String, to newName: String) async -> String? {
        do {
            _ = try await service.renameItem(at: relativePath, to: newName)
            await reload()
            await onStorageChanged()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    public func deletePaths(_ paths: [String]) async {
        do {
            try await service.deleteItems(paths)
            for path in paths {
                selectedPaths.remove(path)
            }
            if selectedPaths.isEmpty {
                isSelecting = false
            }
            errorMessage = nil
            errorIsSearchReload = false
            await reload()
            await onStorageChanged()
        } catch is CancellationError {
            await reload(suppressError: true)
        } catch {
            let message = error.localizedDescription
            await reload(suppressError: true)
            // reload() clears errorMessage on success; restore the
            // delete failure so it is not silently swallowed.
            errorMessage = message
            errorIsSearchReload = false
        }
    }

    public func performTransfer(
        operation: FileTransferOperation,
        paths: [String],
        destinationRelativePath: String
    ) async -> String? {
        do {
            switch operation {
            case .copy:
                _ = try await service.copyItems(paths, toDirectory: destinationRelativePath)
            case .move:
                _ = try await service.moveItems(paths, toDirectory: destinationRelativePath)
            }
            exitSelectionMode()
            errorMessage = nil
            errorIsSearchReload = false
            await reload()
            await onStorageChanged()
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// Share is an explicit tap: its failure alerts even while
    /// searching, unlike search-reload failures.
    public func publishShareFailure(_ message: String) {
        errorMessage = message
        errorIsSearchReload = false
    }

    public func shareURLs(for paths: [String]) -> [URL] {
        paths.compactMap { try? service.resolveURL(forRelativePath: $0) }
    }

    public func listAllDirectories() async -> [FileItem] {
        (try? await service.listAllDirectories()) ?? []
    }
}
