// SPDX-License-Identifier: GPL-3.0-only
import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
import zlib
@testable import Osmium

struct AppearanceTestEnv: Sendable {
    let tempRoot: URL
    let paths: StoragePaths
    let blobStore: JSONBlobStore
    let versionStore: JSONVersionStore
    let journalStore: JSONJournalStore
    let taskStore: JSONTaskStore
    let coordinator: TaskCoordinator
    let persistence: AppearancePersistence

    let springBoardDir: URL
    let webClipsDir: URL
    let posterBoardDir: URL
    let carPlayCacheDir: URL

    let layoutStorageDir: URL
    let iconThemeStorageDir: URL
    let wallpaperStorageDir: URL
    let carPlayStorageDir: URL

    let authorizer: ClosureLocationAuthorizer

    init(name: String = UUID().uuidString, deviceID: String = "test-device-01") throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("OsmiumAppearanceTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        let paths = StoragePaths(rootDirectory: root.appendingPathComponent("OsmiumStore", isDirectory: true))
        try paths.ensureDirectoriesExist()

        let springBoardDir = root.appendingPathComponent("System/SpringBoard", isDirectory: true)
        let webClipsDir = root.appendingPathComponent("System/WebClips", isDirectory: true)
        let posterBoardDir = root.appendingPathComponent("System/PosterBoard", isDirectory: true)
        let carPlayCacheDir = root.appendingPathComponent("System/CarPlayCache", isDirectory: true)

        let layoutStorageDir = root.appendingPathComponent("EngineStorage/Layout", isDirectory: true)
        let iconThemeStorageDir = root.appendingPathComponent("EngineStorage/IconTheme", isDirectory: true)
        let wallpaperStorageDir = root.appendingPathComponent("EngineStorage/Wallpaper", isDirectory: true)
        let carPlayStorageDir = root.appendingPathComponent("EngineStorage/CarPlay", isDirectory: true)

        for dir in [
            springBoardDir,
            webClipsDir,
            posterBoardDir,
            carPlayCacheDir,
            layoutStorageDir,
            iconThemeStorageDir,
            wallpaperStorageDir,
            carPlayStorageDir
        ] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let blobStore = JSONBlobStore(paths: paths)
        let versionStore = JSONVersionStore(paths: paths)
        let journalStore = JSONJournalStore(paths: paths)
        let taskStore = JSONTaskStore(paths: paths)
        let coordinator = TaskCoordinator(taskStore: taskStore)
        let persistence = AppearancePersistence(
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: coordinator,
            deviceID: deviceID
        )

        self.tempRoot = root
        self.paths = paths
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.journalStore = journalStore
        self.taskStore = taskStore
        self.coordinator = coordinator
        self.persistence = persistence
        self.springBoardDir = springBoardDir
        self.webClipsDir = webClipsDir
        self.posterBoardDir = posterBoardDir
        self.carPlayCacheDir = carPlayCacheDir
        self.layoutStorageDir = layoutStorageDir
        self.iconThemeStorageDir = iconThemeStorageDir
        self.wallpaperStorageDir = wallpaperStorageDir
        self.carPlayStorageDir = carPlayStorageDir
        self.authorizer = ClosureLocationAuthorizer(locations: [
            .springBoard: springBoardDir,
            .webClips: webClipsDir,
            .posterBoardContainer: posterBoardDir,
            .carPlayWallpaperCache: carPlayCacheDir
        ])
    }

    func cleanup() {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    func writeIconState(
        pages: [[Any]],
        dock: [String] = ["com.apple.mobilephone", "com.apple.mobilesafari"],
        extraMetadata: [String: Any] = ["metadataVersion": 3, "customFlag": true],
        includeDesired: Bool = true
    ) throws -> (iconStateData: Data, desiredData: Data?) {
        var dict: [String: Any] = extraMetadata
        dict["buttonBar"] = dock
        dict["iconLists"] = pages
        let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .binary, options: 0)
        try data.write(to: springBoardDir.appendingPathComponent("IconState.plist"), options: .atomic)
        if includeDesired {
            try data.write(to: springBoardDir.appendingPathComponent("DesiredIconState.plist"), options: .atomic)
            return (data, data)
        }
        return (data, nil)
    }

    func readPlistDictionary(at url: URL) throws -> [String: Any] {
        let data = try Data(contentsOf: url, options: .uncached)
        let obj = try PropertyListSerialization.propertyList(from: data, options: [], format: nil)
        guard let dict = obj as? [String: Any] else {
            throw NSError(domain: "AppearanceTestEnv", code: 1, userInfo: [NSLocalizedDescriptionKey: "Not a dictionary plist"])
        }
        return dict
    }

    static func makeSolidPNG(width: Int = 64, height: Int = 64, r: UInt8, g: UInt8, b: UInt8) throws -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4] = r
            pixels[i * 4 + 1] = g
            pixels[i * 4 + 2] = b
            pixels[i * 4 + 3] = 255
        }
        let data = Data(pixels)
        guard let provider = CGDataProvider(data: data as CFData),
              let cg = CGImage(
                width: width,
                height: height,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
              ) else {
            throw NSError(domain: "AppearanceTestEnv", code: 2)
        }
        return try CPBitmapTemplate.encodePNG(from: cg)
    }

    struct ZipEntryInput {
        let path: String
        let data: Data
        let deflate: Bool
        let externalAttributes: UInt32
        let overrideCRC32: UInt32?

        init(
            path: String,
            data: Data,
            deflate: Bool = false,
            externalAttributes: UInt32 = (0o100644 << 16),
            overrideCRC32: UInt32? = nil
        ) {
            self.path = path
            self.data = data
            self.deflate = deflate
            self.externalAttributes = externalAttributes
            self.overrideCRC32 = overrideCRC32
        }
    }

    /// Minimal real ZIP archive generator (Stored & Deflate) for self-contained XCTest fixtures.
    static func makeZipArchive(entries: [ZipEntryInput]) throws -> Data {
        var output = Data()
        var centralDirectory = Data()

        func appendUInt16(_ target: inout Data, _ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }
        func appendUInt32(_ target: inout Data, _ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { target.append(contentsOf: $0) }
        }

        for entry in entries {
            let nameBytes = Data(entry.path.utf8)
            let crc = entry.overrideCRC32 ?? SafeZipArchive.crc32Value(entry.data)
            let method: UInt16 = entry.deflate ? 8 : 0
            let payload = entry.deflate ? try deflateRaw(entry.data) : entry.data
            let localOffset = UInt32(output.count)

            // Local file header
            appendUInt32(&output, 0x04034b50)
            appendUInt16(&output, 20)
            appendUInt16(&output, 0)
            appendUInt16(&output, method)
            appendUInt16(&output, 0)
            appendUInt16(&output, 0)
            appendUInt32(&output, crc)
            appendUInt32(&output, UInt32(payload.count))
            appendUInt32(&output, UInt32(entry.data.count))
            appendUInt16(&output, UInt16(nameBytes.count))
            appendUInt16(&output, 0)
            output.append(nameBytes)
            output.append(payload)

            // Central directory header
            appendUInt32(&centralDirectory, 0x02014b50)
            appendUInt16(&centralDirectory, (3 << 8) | 20) // Unix made-by
            appendUInt16(&centralDirectory, 20)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, method)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, crc)
            appendUInt32(&centralDirectory, UInt32(payload.count))
            appendUInt32(&centralDirectory, UInt32(entry.data.count))
            appendUInt16(&centralDirectory, UInt16(nameBytes.count))
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt16(&centralDirectory, 0)
            appendUInt32(&centralDirectory, entry.externalAttributes)
            appendUInt32(&centralDirectory, localOffset)
            centralDirectory.append(nameBytes)
        }

        let cdOffset = UInt32(output.count)
        let cdSize = UInt32(centralDirectory.count)
        output.append(centralDirectory)

        // End of Central Directory
        appendUInt32(&output, 0x06054b50)
        appendUInt16(&output, 0)
        appendUInt16(&output, 0)
        appendUInt16(&output, UInt16(entries.count))
        appendUInt16(&output, UInt16(entries.count))
        appendUInt32(&output, cdSize)
        appendUInt32(&output, cdOffset)
        appendUInt16(&output, 0)
        return output
    }

    private static func deflateRaw(_ input: Data) throws -> Data {
        var stream = z_stream()
        let status = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            -MAX_WBITS,
            8,
            Z_DEFAULT_STRATEGY,
            zlibVersion(),
            Int32(MemoryLayout<z_stream>.size)
        )
        guard status == Z_OK else {
            throw NSError(domain: "AppearanceTestEnv", code: Int(status))
        }
        defer { deflateEnd(&stream) }

        var output = Data()
        let chunkSize = 16_384
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        try input.withUnsafeBytes { rawIn in
            if let base = rawIn.bindMemory(to: Bytef.self).baseAddress {
                stream.next_in = UnsafeMutablePointer(mutating: base)
                stream.avail_in = uInt(rawIn.count)
            }
            var res: Int32 = Z_OK
            while res != Z_STREAM_END {
                buffer.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)
                    res = zlib.deflate(&stream, Z_FINISH)
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        output.append(outPtr, count: produced)
                    }
                }
                if res != Z_OK && res != Z_STREAM_END {
                    throw NSError(domain: "AppearanceTestEnv", code: Int(res))
                }
            }
        }
        return output
    }

    /// Generates a minimal real H.264 `.mov` video file for AVFoundation video descriptor tests.
    static func makeSampleVideo(
        at url: URL,
        frameCount: Int,
        fps: Int32 = 10,
        width: Int = 64,
        height: Int = 64
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA),
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height
            ]
        )
        writer.add(input)
        guard writer.startWriting() else {
            throw writer.error ?? NSError(domain: "AppearanceTestEnv", code: 10)
        }
        writer.startSession(atSourceTime: .zero)

        for frameIndex in 0..<frameCount {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            var pixelBuffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                kCVPixelFormatType_32BGRA,
                nil,
                &pixelBuffer
            )
            guard status == kCVReturnSuccess, let pb = pixelBuffer else {
                throw NSError(domain: "AppearanceTestEnv", code: 11)
            }
            CVPixelBufferLockBaseAddress(pb, [])
            if let base = CVPixelBufferGetBaseAddress(pb) {
                let bytesPerRow = CVPixelBufferGetBytesPerRow(pb)
                memset(base, Int32((frameIndex * 37) % 255), bytesPerRow * height)
            }
            CVPixelBufferUnlockBaseAddress(pb, [])

            let pts = CMTime(value: CMTimeValue(frameIndex), timescale: fps)
            guard adaptor.append(pb, withPresentationTime: pts) else {
                throw writer.error ?? NSError(domain: "AppearanceTestEnv", code: 12)
            }
        }
        input.markAsFinished()
        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? NSError(domain: "AppearanceTestEnv", code: 13)
        }
    }
}
