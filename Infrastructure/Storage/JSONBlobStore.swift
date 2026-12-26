import Foundation

public actor JSONBlobStore: BlobStoreProtocol {
    private let paths: StoragePaths
    private let indexURL: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        self.indexURL = paths.objectsDirectory.appendingPathComponent("blobs.json")
    }

    public func store(data: Data) async throws -> BlobRecord {
        try paths.ensureDirectoriesExist()
        let digest = TextDiffEngine.sha256Hex(data)
        let blobURL = blobFileURL(for: digest)
        let fm = FileManager()

        if fm.fileExists(atPath: blobURL.path) {
            let existingData = try Data(contentsOf: blobURL, options: .uncached)
            let actualDigest = TextDiffEngine.sha256Hex(existingData)
            if actualDigest != digest {
                throw OsmiumError.blobIntegrityFailed(expected: digest, actual: actualDigest)
            }
        } else {
            try AtomicFileIO.writeAtomically(data, to: blobURL)
            let reread = try Data(contentsOf: blobURL, options: .uncached)
            let rereadDigest = TextDiffEngine.sha256Hex(reread)
            if rereadDigest != digest {
                try? fm.removeItem(at: blobURL)
                throw OsmiumError.blobIntegrityFailed(expected: digest, actual: rereadDigest)
            }
        }

        var index = try loadIndex()
        let record: BlobRecord
        if var existing = index[digest] {
            existing.refs += 1
            index[digest] = existing
            record = existing
        } else {
            let created = BlobRecord(digest: digest, bytes: Int64(data.count), refs: 1, createdAt: Date())
            index[digest] = created
            record = created
        }
        try saveIndex(index)
        return record
    }

    public func read(digest: String) async throws -> Data {
        let blobURL = blobFileURL(for: digest)
        let fm = FileManager()
        guard fm.fileExists(atPath: blobURL.path) else {
            throw OsmiumError.blobMissing(digest)
        }
        let data = try Data(contentsOf: blobURL, options: .uncached)
        let actual = TextDiffEngine.sha256Hex(data)
        guard actual == digest else {
            throw OsmiumError.blobIntegrityFailed(expected: digest, actual: actual)
        }
        return data
    }

    public func read(digest: String, maxBytes: Int) async throws -> Data {
        let blobURL = blobFileURL(for: digest)
        let fm = FileManager()
        guard fm.fileExists(atPath: blobURL.path) else {
            throw OsmiumError.blobMissing(digest)
        }
        // Stream with cap: a corrupt/replaced blob must hit the
        // limit, not jetsam (stage 15).
        let handle = try FileHandle(forReadingFrom: blobURL)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maxBytes {
            guard let chunk = try handle.read(
                upToCount: maxBytes + 1 - data.count), !chunk.isEmpty
            else { break }
            data.append(chunk)
        }
        guard data.count <= maxBytes else {
            throw OsmiumError.blobIntegrityFailed(expected: digest, actual: "oversize")
        }
        let actual = TextDiffEngine.sha256Hex(data)
        guard actual == digest else {
            throw OsmiumError.blobIntegrityFailed(expected: digest, actual: actual)
        }
        return data
    }

    public func verify(digest: String) async throws -> Bool {
        let blobURL = blobFileURL(for: digest)
        let fm = FileManager()
        guard fm.fileExists(atPath: blobURL.path) else {
            return false
        }
        let data = try Data(contentsOf: blobURL, options: .uncached)
        return TextDiffEngine.sha256Hex(data) == digest
    }

    public func record(for digest: String) async throws -> BlobRecord? {
        let index = try loadIndex()
        return index[digest]
    }

    public func decrementRef(digest: String) async throws {
        var index = try loadIndex()
        guard var existing = index[digest] else { return }
        existing.refs = max(0, existing.refs - 1)
        index[digest] = existing
        try saveIndex(index)
    }

    private func blobFileURL(for digest: String) -> URL {
        paths.objectsDirectory.appendingPathComponent("\(digest).blob")
    }

    private func loadIndex() throws -> [String: BlobRecord] {
        let fm = FileManager()
        guard fm.fileExists(atPath: indexURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: indexURL, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode([String: BlobRecord].self, from: data)
    }

    private func saveIndex(_ index: [String: BlobRecord]) throws {
        let data = try AtomicFileIO.makeEncoder().encode(index)
        try AtomicFileIO.writeAtomically(data, to: indexURL)
    }
}
