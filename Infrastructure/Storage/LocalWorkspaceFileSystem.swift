import Foundation

public struct LocalWorkspaceFileSystem: WorkspaceFileSystemProtocol {
    private let paths: StoragePaths

    public var workspaceRootURL: URL {
        paths.writeValidationDirectory
    }

    public init(paths: StoragePaths) {
        self.paths = paths
    }

    public func validateRelativePath(_ relativePath: String) throws -> URL {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed == relativePath,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              !trimmed.hasPrefix("."),
              trimmed != ".",
              trimmed != ".."
        else {
            throw OsmiumError.invalidFileName(relativePath)
        }

        let rootStd = paths.writeValidationDirectory.standardizedFileURL
        let candidate = rootStd.appendingPathComponent(trimmed, isDirectory: false).standardizedFileURL
        let rootPrefix = rootStd.path.hasSuffix("/") ? rootStd.path : rootStd.path + "/"
        guard candidate.path.hasPrefix(rootPrefix),
              candidate.deletingLastPathComponent().path == rootStd.path
        else {
            throw OsmiumError.pathOutsideWorkspace(relativePath)
        }
        return candidate
    }

    public func listValidationFiles() async throws -> [WorkspaceFileEntry] {
        try paths.ensureDirectoriesExist()
        let fm = FileManager()
        let urls = try fm.contentsOfDirectory(
            at: paths.writeValidationDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var entries: [WorkspaceFileEntry] = []
        for url in urls {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey])
            guard values.isRegularFile == true else { continue }
            let name = url.lastPathComponent
            entries.append(
                WorkspaceFileEntry(
                    relativePath: name,
                    bytes: Int64(values.fileSize ?? 0),
                    modifiedAt: values.contentModificationDate ?? Date.distantPast
                )
            )
        }
        return entries.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    public func snapshot(relativePath: String) async throws -> FileSnapshot {
        let targetURL = try validateRelativePath(relativePath)
        let fm = FileManager()
        guard fm.fileExists(atPath: targetURL.path) else {
            return .absent
        }
        let data = try Data(contentsOf: targetURL, options: .uncached)
        return FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(data),
            bytes: Int64(data.count)
        )
    }

    public func readFileData(relativePath: String) async throws -> Data? {
        let targetURL = try validateRelativePath(relativePath)
        let fm = FileManager()
        guard fm.fileExists(atPath: targetURL.path) else {
            return nil
        }
        return try Data(contentsOf: targetURL, options: .uncached)
    }

    public func writeStagedFile(data: Data, transactionID: UUID) async throws -> String {
        try paths.ensureDirectoriesExist()
        let stagedName = "\(transactionID.uuidString)-\(UUID().uuidString).tmp"
        let stagedURL = paths.stagingDirectory.appendingPathComponent(stagedName, isDirectory: false)
        try AtomicFileIO.writeAndSync(data, to: stagedURL)
        return stagedName
    }

    public func verifyStagedFile(stagedRelativePath: String) async throws -> (sha256: String, bytes: Int64) {
        let stagedURL = try resolveStagedURL(stagedRelativePath)
        let fm = FileManager()
        guard fm.fileExists(atPath: stagedURL.path) else {
            throw OsmiumError.stagingVerificationFailed
        }
        let data = try Data(contentsOf: stagedURL, options: .uncached)
        return (TextDiffEngine.sha256Hex(data), Int64(data.count))
    }

    public func atomicReplace(stagedRelativePath: String, targetRelativePath: String) async throws {
        try paths.ensureDirectoriesExist()
        let stagedURL = try resolveStagedURL(stagedRelativePath)
        let targetURL = try validateRelativePath(targetRelativePath)
        try AtomicFileIO.atomicRename(from: stagedURL, to: targetURL)
    }

    public func removeTargetFile(relativePath: String) async throws {
        let targetURL = try validateRelativePath(relativePath)
        let fm = FileManager()
        if fm.fileExists(atPath: targetURL.path) {
            try fm.removeItem(at: targetURL)
        }
    }

    public func removeStagedFile(stagedRelativePath: String) async {
        guard let stagedURL = try? resolveStagedURL(stagedRelativePath) else { return }
        let fm = FileManager()
        if fm.fileExists(atPath: stagedURL.path) {
            try? fm.removeItem(at: stagedURL)
        }
    }

    private func resolveStagedURL(_ stagedName: String) throws -> URL {
        guard !stagedName.isEmpty,
              !stagedName.contains("/"),
              !stagedName.contains("\\"),
              !stagedName.contains("..")
        else {
            throw OsmiumError.pathOutsideWorkspace(stagedName)
        }
        return paths.stagingDirectory.appendingPathComponent(stagedName, isDirectory: false).standardizedFileURL
    }
}
