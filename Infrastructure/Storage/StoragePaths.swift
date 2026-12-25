import CryptoKit
import Darwin
import Foundation

public struct StoragePaths: Sendable, Hashable {
    public let rootDirectory: URL
    public let writeValidationDirectory: URL
    public let stagingDirectory: URL
    public let journalDirectory: URL
    public let versionsDirectory: URL
    public let objectsDirectory: URL
    public let stateDirectory: URL

    public init(rootDirectory: URL) {
        self.rootDirectory = rootDirectory.standardizedFileURL
        self.writeValidationDirectory = self.rootDirectory.appendingPathComponent("WriteValidation", isDirectory: true)
        self.stagingDirectory = self.writeValidationDirectory.appendingPathComponent(".staging", isDirectory: true)
        self.journalDirectory = self.rootDirectory.appendingPathComponent("journal", isDirectory: true)
        self.versionsDirectory = self.rootDirectory.appendingPathComponent("versions", isDirectory: true)
        self.objectsDirectory = self.rootDirectory.appendingPathComponent("objects", isDirectory: true)
        self.stateDirectory = self.rootDirectory.appendingPathComponent("state", isDirectory: true)
    }

    public static func defaultApplicationSupport() throws -> StoragePaths {
        let fm = FileManager()
        guard let base = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw OsmiumError.ioFailed("Unable to locate Application Support directory.")
        }
        return StoragePaths(rootDirectory: base.appendingPathComponent("Osmium", isDirectory: true))
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager()
        let directories = [
            rootDirectory,
            writeValidationDirectory,
            stagingDirectory,
            journalDirectory,
            versionsDirectory,
            objectsDirectory,
            stateDirectory
        ]
        for directory in directories {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
    }

    public func sanitizedAssetDirectoryName(for assetID: String) -> String {
        let digest = SHA256.hash(data: Data(assetID.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

enum AtomicFileIO {
    static func writeAtomically(_ data: Data, to destinationURL: URL) throws {
        let fm = FileManager()
        let parentDir = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(".tmp-\(UUID().uuidString)")
        do {
            try writeAndSync(data, to: tempURL)
            try atomicRename(from: tempURL, to: destinationURL)
        } catch {
            try? fm.removeItem(at: tempURL)
            throw error
        }
    }

    static func writeAndSync(_ data: Data, to fileURL: URL) throws {
        let fm = FileManager()
        if !fm.createFile(atPath: fileURL.path, contents: nil) {
            throw OsmiumError.ioFailed("Failed to create file at \(fileURL.lastPathComponent).")
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
        try handle.synchronize()
    }

    static func atomicRename(from sourceURL: URL, to destinationURL: URL) throws {
        let result: Int32 = sourceURL.withUnsafeFileSystemRepresentation { src in
            destinationURL.withUnsafeFileSystemRepresentation { dst in
                guard let src, let dst else { return -1 }
                return Darwin.rename(src, dst)
            }
        }
        if result != 0 {
            let code = errno
            let message = String(cString: strerror(code))
            throw OsmiumError.ioFailed("Atomic replace failed (\(code)): \(message)")
        }
        if let handle = try? FileHandle(forReadingFrom: destinationURL) {
            _ = Darwin.fsync(handle.fileDescriptor)
            try? handle.close()
        }
    }

    static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
