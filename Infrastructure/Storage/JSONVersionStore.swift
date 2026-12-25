import Foundation

public actor JSONVersionStore: VersionStoreProtocol {
    private let paths: StoragePaths
    private let indexURL: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        self.indexURL = paths.versionsDirectory.appendingPathComponent("index.json")
    }

    public func save(manifest: VersionManifest, relativePath: String, pinned: Bool) async throws -> VersionRecord {
        try paths.ensureDirectoriesExist()

        let manifestData = try AtomicFileIO.makeEncoder().encode(manifest)
        let manifestHash = TextDiffEngine.sha256Hex(manifestData)

        let assetDir = paths.versionsDirectory.appendingPathComponent(
            paths.sanitizedAssetDirectoryName(for: manifest.assetID),
            isDirectory: true
        )
        let versionDir = assetDir.appendingPathComponent(manifest.versionID.uuidString, isDirectory: true)
        let manifestURL = versionDir.appendingPathComponent("manifest.json")
        try AtomicFileIO.writeAtomically(manifestData, to: manifestURL)

        let primaryEntry = manifest.entries.first
        let record = VersionRecord(
            id: manifest.versionID,
            assetID: manifest.assetID,
            relativePath: relativePath,
            parentVersionID: manifest.parentVersionID,
            manifestHash: manifestHash,
            direction: manifest.direction,
            existed: primaryEntry?.existed ?? false,
            contentDigest: primaryEntry?.blobDigest,
            bytes: primaryEntry?.bytes ?? 0,
            pinned: pinned,
            createdAt: manifest.createdAt,
            taskID: manifest.taskID,
            note: manifest.note
        )

        var records = try loadIndex()
        records.removeAll { $0.id == record.id }
        records.append(record)
        records.sort { $0.createdAt > $1.createdAt }
        try saveIndex(records)

        return record
    }

    public func version(id: UUID) async throws -> VersionRecord? {
        try loadIndex().first { $0.id == id }
    }

    public func manifest(for versionID: UUID, assetID: String) async throws -> VersionManifest? {
        let assetDir = paths.versionsDirectory.appendingPathComponent(
            paths.sanitizedAssetDirectoryName(for: assetID),
            isDirectory: true
        )
        let manifestURL = assetDir
            .appendingPathComponent(versionID.uuidString, isDirectory: true)
            .appendingPathComponent("manifest.json")

        let fm = FileManager()
        guard fm.fileExists(atPath: manifestURL.path) else {
            return nil
        }
        let data = try Data(contentsOf: manifestURL, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode(VersionManifest.self, from: data)
    }

    public func versions(for assetID: String) async throws -> [VersionRecord] {
        try loadIndex()
            .filter { $0.assetID == assetID }
            .sorted { $0.createdAt > $1.createdAt }
    }

    public func allVersions() async throws -> [VersionRecord] {
        try loadIndex().sorted { $0.createdAt > $1.createdAt }
    }

    public func latestVersion(for assetID: String) async throws -> VersionRecord? {
        try await versions(for: assetID).first
    }

    private func loadIndex() throws -> [VersionRecord] {
        let fm = FileManager()
        guard fm.fileExists(atPath: indexURL.path) else {
            return []
        }
        let data = try Data(contentsOf: indexURL, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode([VersionRecord].self, from: data)
    }

    private func saveIndex(_ records: [VersionRecord]) throws {
        let data = try AtomicFileIO.makeEncoder().encode(records)
        try AtomicFileIO.writeAtomically(data, to: indexURL)
    }
}
