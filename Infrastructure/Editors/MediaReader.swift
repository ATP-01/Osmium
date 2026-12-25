//
//  MediaReader.swift
//  Osmium
//
//  Generation-validated single-descriptor media file reader and AVFoundation
//  streaming resource loader adapted from WQ Files (WQMediaStream.h/.m).
//

import AVFoundation
import Darwin
import Foundation
import ObjectiveC
import UniformTypeIdentifiers

// MARK: - Single-Descriptor Generation-Validated Reader (WQMediaFileReader)

/// Reads a media file through one open regular-file descriptor using `pread`.
/// Every read revalidates `(st_dev, st_ino, st_size, st_mtimespec)` against the
/// snapshot captured at creation and fails closed on truncation, growth, or
/// in-place rewrite. Replacing the path via rename is harmless because the open
/// descriptor continues reading the original inode.
public final class MediaFileReader: MediaRangeReaderProtocol, @unchecked Sendable {
    public let size: UInt64
    public let originGeneration: FileGenerationStamp

    private let lock = NSLock()
    private let hooks: POSIXIOHooks
    private var fd: Int32
    private var ownsDescriptor: Bool

    public convenience init(url: URL, hooks: POSIXIOHooks = .system) throws {
        let descriptor = try POSIXFileIO.openRegularForReading(at: url)
        try self.init(takingOwnershipOfDescriptor: descriptor, hooks: hooks)
    }

    /// Takes ownership of `fd` (closing it immediately if invalid or not a regular file).
    public init(takingOwnershipOfDescriptor fd: Int32, hooks: POSIXIOHooks = .system) throws {
        guard fd >= 0 else {
            throw EditorError.invalidInput("Invalid file descriptor (\(fd)).")
        }
        var st = stat()
        guard Darwin.fstat(fd, &st) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw EditorError.posixFailure(operation: "fstat", code: err, message: POSIXFileIO.errnoMessage(err))
        }
        guard let stamp = POSIXFileIO.generationStamp(from: st) else {
            Darwin.close(fd)
            throw EditorError.notARegularFile("File descriptor does not refer to a regular file.")
        }
        self.fd = fd
        self.ownsDescriptor = true
        self.hooks = hooks
        self.originGeneration = stamp
        self.size = stamp.size
    }

    deinit {
        if ownsDescriptor && fd >= 0 {
            Darwin.close(fd)
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if ownsDescriptor && fd >= 0 {
            Darwin.close(fd)
            fd = -1
            ownsDescriptor = false
        }
    }

    /// Reads `min(length, size - offset)` bytes, verifying generation stability after `pread`.
    public func read(offset: UInt64, length: Int) throws -> Data {
        guard length >= 0 else {
            throw EditorError.invalidInput("Read length must be non-negative.")
        }
        guard offset <= size else {
            throw EditorError.readPastEnd(offset: offset, fileSize: size)
        }
        let want = Int(min(UInt64(length), size - offset))

        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else {
            throw EditorError.invalidInput("MediaFileReader is closed.")
        }

        let data = try POSIXFileIO.preadRange(
            fd: fd,
            offset: offset,
            length: want,
            requireExactLength: false,
            hooks: hooks
        )

        let now = try POSIXFileIO.captureGeneration(fd: fd)
        guard now == originGeneration else {
            throw EditorError.generationChanged("The file changed while it was being read.")
        }
        guard data.count == want else {
            throw EditorError.shortRead(expected: want, actual: data.count)
        }
        return data
    }
}

// MARK: - AVAssetResourceLoader Streaming Bridge (WQMediaStream)

private enum MediaStreamAssociatedKeys {
    nonisolated(unsafe) static var loader: UInt8 = 0
}

public final class MediaStreamLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let customScheme = "osmiummedia"
    public static let chunkSize = 512 * 1024

    public typealias RangeReadHandler = @Sendable (_ offset: UInt64, _ length: Int) throws -> Data
    public typealias FailureHandler = @Sendable (_ reason: String) -> Void

    public let contentType: String
    public let size: UInt64

    private let readHandler: RangeReadHandler
    private let onFailure: FailureHandler?
    private let readQueue = DispatchQueue(label: "osmium.media.read")
    private let stateLock = NSLock()
    private var hasFailed = false
    private var statusObservation: NSKeyValueObservation?

    public init(
        contentType: String,
        size: UInt64,
        read: @escaping RangeReadHandler,
        onFailure: FailureHandler? = nil
    ) {
        self.contentType = contentType
        self.size = size
        self.readHandler = read
        self.onFailure = onFailure
        super.init()
    }

    deinit {
        statusObservation?.invalidate()
    }

    /// Synchronous range helper clamped to `size`, useful for unit tests and direct probing.
    public func data(forOffset offset: UInt64, length: Int) throws -> Data {
        guard offset < size else { return Data() }
        let want = Int(min(UInt64(max(0, length)), size - offset))
        return try readHandler(offset, want)
    }

    fileprivate func observePlayerItem(_ item: AVPlayerItem) {
        let observation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            guard let self, observedItem.status == .failed else { return }
            var reason = observedItem.error?.localizedDescription ?? "The player failed."
            if let nsError = observedItem.error as NSError?,
               let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError {
                reason += " (\(underlying.domain) \(underlying.code))"
            }
            self.reportFailureOnce(reason)
        }
        stateLock.lock()
        statusObservation = observation
        stateLock.unlock()
    }

    private func reportFailureOnce(_ reason: String) {
        let handler = onFailure
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let alreadyFailed = self.hasFailed
            self.hasFailed = true
            self.stateLock.unlock()
            if !alreadyFailed {
                handler?(reason)
            }
        }
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard loadingRequest.request.url?.scheme == Self.customScheme else {
            return false
        }

        if let info = loadingRequest.contentInformationRequest {
            info.contentType = contentType
            info.contentLength = Int64(min(size, UInt64(Int64.max)))
            info.isByteRangeAccessSupported = true
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }

        // Perform reads off the loader queue in 512 KiB chunks so seeks can cancel mid-request.
        let totalSize = Int64(min(size, UInt64(Int64.max)))
        readQueue.async { [weak self] in
            guard let self else { return }
            let start = dataRequest.currentOffset
            let requestedEnd = dataRequest.requestsAllDataToEndOfResource
                ? totalSize
                : dataRequest.requestedOffset + Int64(dataRequest.requestedLength)
            let end = min(requestedEnd, totalSize)
            var offset = start

            while offset < end {
                if loadingRequest.isCancelled || loadingRequest.isFinished { return }
                let length = Int(min(Int64(Self.chunkSize), end - offset))
                do {
                    let chunk = try self.data(forOffset: UInt64(offset), length: length)
                    if chunk.isEmpty {
                        if loadingRequest.isCancelled || loadingRequest.isFinished { return }
                        let reason = "The file could not be read."
                        loadingRequest.finishLoading(
                            with: NSError(
                                domain: "OsmiumMediaStream",
                                code: 1,
                                userInfo: [NSLocalizedDescriptionKey: reason]
                            )
                        )
                        self.reportFailureOnce(reason)
                        return
                    }
                    dataRequest.respond(with: chunk)
                    offset += Int64(chunk.count)
                } catch {
                    if loadingRequest.isCancelled || loadingRequest.isFinished { return }
                    let reason = error.localizedDescription
                    loadingRequest.finishLoading(
                        with: NSError(
                            domain: "OsmiumMediaStream",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: reason]
                        )
                    )
                    self.reportFailureOnce(reason)
                    return
                }
            }

            if !loadingRequest.isCancelled && !loadingRequest.isFinished {
                loadingRequest.finishLoading()
            }
        }
        return true
    }
}

// MARK: - MediaReader SwiftUI-Callable Facade

public struct MediaReader: Sendable {
    private static let defaultMediaExtensions: Set<String> = [
        "mp3", "m4a", "m4b", "aac", "wav", "aif", "aiff", "caf", "flac", "alac",
        "mp4", "m4v", "mov", "3gp", "3g2"
    ]

    private let hooks: POSIXIOHooks

    public init(hooks: POSIXIOHooks = .system) {
        self.hooks = hooks
    }

    /// Whether a file opens in the media player by default. Local HLS playlists
    /// (`.m3u8`) are intentionally excluded because their segments cannot be resolved.
    public static func opensAsMediaByDefault(fileName: String) -> Bool {
        let ext = (fileName as NSString).pathExtension.lowercased()
        return defaultMediaExtensions.contains(ext)
    }

    /// Returns the UTType identifier for streaming playback, or `nil` if unsupported.
    public static func contentType(forFileName fileName: String) -> String? {
        let ext = (fileName as NSString).pathExtension.lowercased()
        guard !ext.isEmpty, ext != "m3u8" else { return nil }
        guard let type = UTType(filenameExtension: ext),
              type.conforms(to: .audiovisualContent)
        else {
            return nil
        }
        return type.identifier
    }

    public func openFileReader(at url: URL) throws -> MediaFileReader {
        try MediaFileReader(url: url, hooks: hooks)
    }

    public func makeStreamLoader(
        fileName: String,
        size: UInt64,
        read: @escaping MediaStreamLoader.RangeReadHandler,
        onFailure: MediaStreamLoader.FailureHandler? = nil
    ) -> MediaStreamLoader? {
        guard size > 0, let type = Self.contentType(forFileName: fileName) else {
            return nil
        }
        return MediaStreamLoader(contentType: type, size: size, read: read, onFailure: onFailure)
    }

    public func makeAsset(
        fileName: String,
        size: UInt64,
        read: @escaping MediaStreamLoader.RangeReadHandler
    ) -> AVURLAsset? {
        guard let loader = makeStreamLoader(fileName: fileName, size: size, read: read) else {
            return nil
        }
        return Self.attachAsset(fileName: fileName, loader: loader)
    }

    public func makePlayerItem(
        fileName: String,
        size: UInt64,
        read: @escaping MediaStreamLoader.RangeReadHandler,
        onFailure: @escaping MediaStreamLoader.FailureHandler
    ) -> AVPlayerItem? {
        guard let loader = makeStreamLoader(fileName: fileName, size: size, read: read, onFailure: onFailure),
              let asset = Self.attachAsset(fileName: fileName, loader: loader)
        else {
            return nil
        }
        let item = AVPlayerItem(asset: asset)
        loader.observePlayerItem(item)
        objc_setAssociatedObject(item, &MediaStreamAssociatedKeys.loader, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return item
    }

    /// Convenience factory binding a generation-validated `MediaFileReader` directly to an `AVPlayerItem`.
    public func makeStreamingPlayerItem(
        at url: URL,
        onFailure: @escaping MediaStreamLoader.FailureHandler
    ) throws -> (item: AVPlayerItem, reader: MediaFileReader) {
        let reader = try openFileReader(at: url)
        guard let item = makePlayerItem(
            fileName: url.lastPathComponent,
            size: reader.size,
            read: { offset, length in
                try reader.read(offset: offset, length: length)
            },
            onFailure: onFailure
        ) else {
            reader.close()
            throw EditorError.unsupportedFormat("Unsupported media format or empty file: \(url.lastPathComponent)")
        }
        return (item, reader)
    }

    private static func attachAsset(fileName: String, loader: MediaStreamLoader) -> AVURLAsset? {
        let lastName = (fileName as NSString).lastPathComponent
        let escaped = lastName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? "media"
        guard let url = URL(string: "\(MediaStreamLoader.customScheme)://media/\(escaped)") else {
            return nil
        }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(loader, queue: DispatchQueue(label: "osmium.media.loader"))
        objc_setAssociatedObject(asset, &MediaStreamAssociatedKeys.loader, loader, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        return asset
    }
}
