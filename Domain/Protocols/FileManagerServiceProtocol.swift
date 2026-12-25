import Foundation

public protocol FileManagerServiceProtocol: Sendable {
    var rootURL: URL { get }

    func resolveURL(forRelativePath relativePath: String) throws -> URL
    func validateItemName(_ name: String) throws -> String

    func listDirectory(
        relativePath: String,
        sort: FileSortOption,
        ascending: Bool,
        foldersFirst: Bool
    ) async throws -> [FileItem]

    func search(
        query: String,
        inDirectory relativePath: String,
        scope: FileSearchScope,
        sort: FileSortOption,
        ascending: Bool,
        foldersFirst: Bool
    ) async throws -> [FileItem]

    func createDirectory(name: String, inDirectory parentRelativePath: String) async throws -> FileItem
    func createTextFile(name: String, content: String, inDirectory parentRelativePath: String) async throws -> FileSaveResult
    func readTextFile(relativePath: String) async throws -> LoadedTextFile
    func saveTextFile(relativePath: String, content: String, expectedBaseHash: String?) async throws -> FileSaveResult
    func restoreVersion(versionID: UUID, relativePath: String, expectedBaseExisted: Bool, expectedBaseHash: String?) async throws -> WriteReceipt
    func currentSnapshot(relativePath: String) async throws -> FileSnapshot
    func itemInfo(relativePath: String) async throws -> (item: FileItem, sha256: String?)

    func renameItem(at relativePath: String, to newName: String) async throws -> FileItem
    func copyItems(_ relativePaths: [String], toDirectory destinationRelativePath: String) async throws -> [FileItem]
    func moveItems(_ relativePaths: [String], toDirectory destinationRelativePath: String) async throws -> [FileItem]
    func deleteItems(_ relativePaths: [String]) async throws

    func listAllDirectories() async throws -> [FileItem]
    func storageUsage() async throws -> StorageUsageInfo
    func workspaceBreakdown() async throws -> WorkspaceStorageBreakdown
    func clearTemporaryDirectory() async throws -> (removedCount: Int, freedBytes: Int64)
}
