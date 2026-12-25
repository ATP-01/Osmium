// SPDX-License-Identifier: GPL-3.0-only
import AVFAudio
import CoreGraphics
import Darwin
import Foundation
import ImageIO
import UniformTypeIdentifiers
@testable import Osmium

struct MediaTestEnvironment: Sendable {
    let tempRoot: URL
    let paths: StoragePaths
    let storageDirectory: URL
    let journalStore: JSONJournalStore
    let blobStore: JSONBlobStore

    init(name: String) throws {
        let fm = FileManager()
        let root = fm.temporaryDirectory
            .appendingPathComponent("OsmiumMediaTests-\(name)-\(UUID().uuidString)", isDirectory: true)
        let paths = StoragePaths(rootDirectory: root.appendingPathComponent("OsmiumStorage", isDirectory: true))
        try paths.ensureDirectoriesExist()
        let storageDir = root.appendingPathComponent("MediaEngineStorage", isDirectory: true)
        try fm.createDirectory(at: storageDir, withIntermediateDirectories: true)

        self.tempRoot = root
        self.paths = paths
        self.storageDirectory = storageDir
        self.journalStore = JSONJournalStore(paths: paths)
        self.blobStore = JSONBlobStore(paths: paths)
    }

    func cleanup() {
        try? FileManager().removeItem(at: tempRoot)
    }
}

enum MediaSampleFactory {
    static func makeToneWAV(
        frequency: Double = 440,
        duration: Double = 0.25,
        sampleRate: Double = 44_100,
        channels: UInt32 = 1,
        amplitude: Float = 0.4
    ) throws -> Data {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        return try renderTone(
            fileExtension: "wav",
            settings: settings,
            frequency: frequency,
            duration: duration,
            sampleRate: sampleRate,
            channels: channels,
            amplitude: amplitude
        )
    }

    static func makeToneCAF(
        frequency: Double = 520,
        duration: Double = 0.25,
        sampleRate: Double = 44_100,
        channels: UInt32 = 1,
        amplitude: Float = 0.4
    ) throws -> Data {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false
        ]
        return try renderTone(
            fileExtension: "caf",
            settings: settings,
            frequency: frequency,
            duration: duration,
            sampleRate: sampleRate,
            channels: channels,
            amplitude: amplitude
        )
    }

    static func makeToneM4A(
        frequency: Double = 660,
        duration: Double = 0.25,
        sampleRate: Double = 44_100,
        channels: UInt32 = 1,
        amplitude: Float = 0.4
    ) throws -> Data {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVEncoderBitRateKey: 128_000
        ]
        return try renderTone(
            fileExtension: "m4a",
            settings: settings,
            frequency: frequency,
            duration: duration,
            sampleRate: sampleRate,
            channels: channels,
            amplitude: amplitude
        )
    }

    private static func renderTone(
        fileExtension: String,
        settings: [String: Any],
        frequency: Double,
        duration: Double,
        sampleRate: Double,
        channels: UInt32,
        amplitude: Float
    ) throws -> Data {
        let fm = FileManager()
        let url = fm.temporaryDirectory.appendingPathComponent("sample-\(UUID().uuidString).\(fileExtension)")
        defer { try? fm.removeItem(at: url) }

        let totalFrames = AVAudioFrameCount(max(1, Int((duration * sampleRate).rounded())))
        try autoreleasepool {
            let file = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: totalFrames),
                  let channelData = buffer.floatChannelData
            else {
                throw MediaCustomizationError.audioDecodingFailed("Unable to allocate sample buffer.")
            }
            buffer.frameLength = totalFrames
            let twoPiF = 2.0 * Double.pi * frequency / sampleRate
            for frame in 0..<Int(totalFrames) {
                let sample = amplitude * Float(sin(twoPiF * Double(frame)))
                for ch in 0..<Int(channels) {
                    channelData[ch][frame] = sample
                }
            }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    static func makeSolidPNG(
        width: Int,
        height: Int,
        r: CGFloat,
        g: CGFloat,
        b: CGFloat,
        a: CGFloat = 1.0
    ) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                  data: nil,
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bytesPerRow: width * 4,
                  space: space,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else {
            throw MediaCustomizationError.invalidImage("Unable to create test PNG context.")
        }
        ctx.setFillColor(red: r, green: g, blue: b, alpha: a)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else {
            throw MediaCustomizationError.invalidImage("Unable to extract CGImage.")
        }
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw MediaCustomizationError.invalidImage("Unable to create PNG destination.")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw MediaCustomizationError.invalidImage("Unable to finalize PNG destination.")
        }
        return data as Data
    }

    static func inode(of url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return UInt64(info.st_ino)
    }
}
