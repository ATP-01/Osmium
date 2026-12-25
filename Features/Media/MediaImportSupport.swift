// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import Foundation
import Observation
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
    public static func readFile(at url: URL) throws -> MediaImportedFile {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        let data = try Data(contentsOf: url, options: .uncached)
        return MediaImportedFile(fileName: url.lastPathComponent, data: data)
    }

    /// Copies a picked directory into Osmium-owned temporary storage so engines
    /// can enumerate it after the security scope is released.
    public static func stageDirectory(at url: URL, prefix: String) throws -> URL {
        let fm = FileManager()
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }

        let destinationRoot = fm.temporaryDirectory
            .appendingPathComponent("OsmiumMediaImport", isDirectory: true)
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: destinationRoot, withIntermediateDirectories: true)

        var isDirectory: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            throw MediaCustomizationError.fileNotFound(url.lastPathComponent)
        }

        if isDirectory.boolValue {
            try fm.copyItem(at: url, to: destinationRoot.appendingPathComponent(url.lastPathComponent, isDirectory: true))
        } else {
            try fm.copyItem(at: url, to: destinationRoot.appendingPathComponent(url.lastPathComponent, isDirectory: false))
        }
        return destinationRoot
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
    public static func image(from data: Data?) -> UIImage? {
        guard let data, !data.isEmpty else { return nil }
        return UIImage(data: data)
    }
}
