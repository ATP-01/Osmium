import Foundation

public struct WorkspaceFileEntry: Sendable, Hashable {
    public let relativePath: String
    public let bytes: Int64
    public let modifiedAt: Date

    public init(relativePath: String, bytes: Int64, modifiedAt: Date) {
        self.relativePath = relativePath
        self.bytes = bytes
        self.modifiedAt = modifiedAt
    }
}

public protocol WorkspaceFileSystemProtocol: Sendable {
    var workspaceRootURL: URL { get }

    func validateRelativePath(_ relativePath: String) throws -> URL
    func listValidationFiles() async throws -> [WorkspaceFileEntry]
    func snapshot(relativePath: String) async throws -> FileSnapshot
    func readFileData(relativePath: String) async throws -> Data?
    func writeStagedFile(data: Data, transactionID: UUID) async throws -> String
    func verifyStagedFile(stagedRelativePath: String) async throws -> (sha256: String, bytes: Int64)
    func atomicReplace(stagedRelativePath: String, targetRelativePath: String) async throws
    func removeTargetFile(relativePath: String) async throws
    func removeStagedFile(stagedRelativePath: String) async
}
