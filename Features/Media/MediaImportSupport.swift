// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation
import Observation
import ImageIO
import UIKit

// MARK: - Imported File

/// A file the user picked from the document browser, held in memory as a
/// page-local draft. Nothing is written to a device target from here.
public struct MediaImportedFile: Sendable, Hashable {
    public let fileName: String
    public let data: Data

    public init(fileName: String, data: Data) {
        self.fileName = fileName
        self.data = data
    }

    public var fileExtension: String {
        (fileName as NSString).pathExtension.lowercased()
    }

    public var byteCount: Int { data.count }

    public var isEmpty: Bool { data.isEmpty }
}

public enum MediaDocumentImport {
    /// Reads a security-scoped URL handed over by `fileImporter`.
    /// In-memory import cap: a huge renamed file must hit a size
    /// error, not jetsam (stage 14).
    public static let maximumImportBytes = 64 * 1024 * 1024

    public static func readFile(at url: URL) throws -> MediaImportedFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var data = Data()
        while data.count <= maximumImportBytes {
            guard let chunk = try handle.read(
                upToCount: maximumImportBytes + 1 - data.count),
                !chunk.isEmpty
            else { break }
            data.append(chunk)
        }
        guard data.count <= maximumImportBytes else {
            // Generic import cap, not an audio limit: artwork/log/
            // records imports share this reader (stage 15).
            throw MediaCustomizationError.ioFailed(
                "\(url.lastPathComponent) exceeds \(maximumImportBytes / 1024 / 1024) MB import limit.")
        }
        return MediaImportedFile(fileName: url.lastPathComponent, data: data)
    }

    /// Copies a picked directory into Osmium-owned temporary storage so engines
    /// can enumerate it after the security scope is released.
    /// Bounded (stage 15): file-count and total-byte caps checked
    /// during enumeration, unknown sizes fail closed, symlinks are
    /// not followed, and a failed copy removes the staged tree.
    public static func stageDirectory(at url: URL, prefix: String) throws -> URL {
        let fm = FileManager()
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw MediaCustomizationError.fileNotFound(url.lastPathComponent)
        }

        let destinationRoot = fm.temporaryDirectory
            .appendingPathComponent("OsmiumMediaImport", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)
            let destination = destinationRoot
                .appendingPathComponent(url.lastPathComponent, isDirectory: isDirectory.boolValue)
            if isDirectory.boolValue {
                try copyTreeBounded(from: url, to: destination)
            } else {
                let size = try boundedFileSize(at: url)
                guard size <= maximumImportBytes else {
                    throw MediaCustomizationError.ioFailed(
                        "\(url.lastPathComponent) exceeds \(maximumImportBytes / 1024 / 1024) MB import limit.")
                }
                try fm.copyItem(at: url, to: destination)
            }
        } catch {
            try? fm.removeItem(at: destinationRoot)
            throw error
        }
        return destinationRoot
    }

    private static func boundedFileSize(at url: URL) throws -> Int {
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, let size = values.fileSize else {
            throw MediaCustomizationError.ioFailed(
                "Cannot verify size of \(url.lastPathComponent).")
        }
        return size
    }

    private static func copyTreeBounded(from source: URL, to destination: URL) throws {
        let fm = FileManager()
        let maxFiles = 512
        let maxTotalBytes = 256 * 1024 * 1024
        try fm.createDirectory(at: destination, withIntermediateDirectories: true)
        guard let enumerator = fm.enumerator(
            at: source,
            includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey,
                                         .fileSizeKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw MediaCustomizationError.ioFailed(
                "Cannot list \(source.lastPathComponent).")
        }
        var fileCount = 0
        var totalBytes = 0
        for case let item as URL in enumerator {
            let values = try item.resourceValues(
                forKeys: [.isRegularFileKey, .isDirectoryKey,
                          .fileSizeKey, .isSymbolicLinkKey])
            if values.isSymbolicLink == true { continue }
            let relative = String(item.path.dropFirst(source.path.count + 1))
            let target = destination.appendingPathComponent(relative)
            if values.isDirectory == true {
                // Empty directories count too (stage 19): a tree of
                // a million empty dirs must not loop unbounded.
                fileCount += 1
                guard fileCount <= maxFiles else {
                    throw MediaCustomizationError.ioFailed(
                        "\(source.lastPathComponent) exceeds import limits (\(maxFiles) files / \(maxTotalBytes / 1024 / 1024) MB).")
                }
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }
            guard values.isRegularFile == true, let size = values.fileSize else {
                throw MediaCustomizationError.ioFailed(
                    "Cannot verify size of \(item.lastPathComponent).")
            }
            fileCount += 1
            guard fileCount <= maxFiles, size <= maxTotalBytes - totalBytes else {
                throw MediaCustomizationError.ioFailed(
                    "\(source.lastPathComponent) exceeds import limits (\(maxFiles) files / \(maxTotalBytes / 1024 / 1024) MB).")
            }
            totalBytes += size
            try fm.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true)
            try fm.copyItem(at: item, to: target)
            // TOCTOU: file grew between stat and copy.
            let copied = try target.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard copied <= size else {
                throw MediaCustomizationError.ioFailed(
                    "\(item.lastPathComponent) changed size during import.")
            }
        }
    }

    public static func discardStagedDirectory(_ url: URL) {
        try? FileManager().removeItem(at: url)
    }
}

// MARK: - Temporary Export

public enum MediaTemporaryExport {
    /// Writes exported bytes to a shareable temporary file and returns its URL.
    public static func write(_ data: Data, suggestedName: String) throws -> URL {
        let fm = FileManager()
        let directory = fm.temporaryDirectory
            .appendingPathComponent("OsmiumMediaExport", isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let safeName = suggestedName.isEmpty ? "osmium-export" : suggestedName
        let url = directory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent(safeName, isDirectory: false)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)

        let reread = try Data(contentsOf: url, options: .uncached)
        guard reread == data else {
            throw MediaCustomizationError.verificationFailed(
                path: safeName,
                detail: "Exported bytes did not match after writing."
            )
        }
        return url
    }
}

// MARK: - Audio Preview

/// Plays in-memory audio drafts and current device bytes for comparison.
@MainActor
@Observable
public final class MediaAudioPreviewPlayer {
    public private(set) var playingIdentifier: String?
    public private(set) var lastError: String?

    @ObservationIgnored private var player: AVAudioPlayer?

    public init() {}

    public func isPlaying(_ identifier: String) -> Bool {
        playingIdentifier == identifier
    }

    public func toggle(identifier: String, data: Data) {
        if playingIdentifier == identifier {
            stop()
            return
        }
        stop()
        guard !data.isEmpty else {
            lastError = NSLocalizedString("media.preview.empty_audio", comment: "")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)

            let created = try AVAudioPlayer(data: data)
            created.prepareToPlay()
            guard created.play() else {
                lastError = NSLocalizedString("media.preview.play_failed", comment: "")
                return
            }
            player = created
            playingIdentifier = identifier
            lastError = nil
        } catch {
            lastError = error.localizedDescription
            playingIdentifier = nil
        }
    }

    public func stop() {
        player?.stop()
        player = nil
        playingIdentifier = nil
    }
}

// MARK: - Image Preview

public enum MediaImagePreview {
    /// Bounded thumbnail decode: a small file declaring huge
    /// dimensions must not materialize a GB bitmap in body (stage 17).
    public static func image(from data: Data?) -> UIImage? {
        guard let data, !data.isEmpty,
            let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int,
            let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0, width <= 16384, height <= 16384,
            width * height <= 64_000_000,
            let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 448,
                kCGImageSourceCreateThumbnailWithTransform: true,
            ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail)
    }
}
