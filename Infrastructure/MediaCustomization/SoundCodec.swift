// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX AppSoundCodec.swift (GPL-3.0-only)
// and Regitela CallTone.swift SilentAudio / CAFSilence (GPL-3.0-only).
import AVFAudio
import Foundation

public struct SoundCodec: SoundCodecProtocol, Sendable {
    public static let maximumDuration: Double = 29.99
    public static let maximumFileBytes: Int = 32 * 1024 * 1024
    public static let silencePeakThreshold: Float = 2.0 / 32768.0
    public static let supportedExtensions: Set<String> = [
        "wav", "caf", "aif", "aiff", "m4a", "mp3", "aac", "flac"
    ]
    private static let passthroughOnlyExtensions: Set<String> = ["mp3", "flac", "aac"]

    public init() {}

    public func inspect(
        _ data: Data,
        fileExtension: String,
        maxDuration: Double? = SoundCodec.maximumDuration
    ) throws -> AudioStreamInfo {
        let suffix = fileExtension.lowercased()
        guard Self.supportedExtensions.contains(suffix) else {
            throw MediaCustomizationError.unsupportedAudioFormat(fileExtension)
        }
        guard !data.isEmpty, data.count <= Self.maximumFileBytes else {
            throw MediaCustomizationError.audioLimitsExceeded(
                "Audio must be non-empty and at most 32 MB."
            )
        }

        return try withTemporaryDirectory { folder in
            let url = folder.appendingPathComponent("sound").appendingPathExtension(suffix)
            try data.write(to: url)
            let file: AVAudioFile
            do {
                file = try AVAudioFile(forReading: url)
            } catch {
                throw MediaCustomizationError.audioDecodingFailed(error.localizedDescription)
            }
            let sampleRate = file.processingFormat.sampleRate
            guard sampleRate.isFinite, sampleRate > 0 else {
                throw MediaCustomizationError.audioDecodingFailed("Invalid sample rate.")
            }
            let duration = Double(file.length) / sampleRate
            guard file.length > 0, duration.isFinite, duration > 0 else {
                throw MediaCustomizationError.audioLimitsExceeded("Audio has zero duration.")
            }
            if let maxDuration, duration > maxDuration {
                throw MediaCustomizationError.audioLimitsExceeded(
                    String(format: "Duration %.2fs exceeds %.2fs limit.", duration, maxDuration)
                )
            }
            let peak = try Self.decodePeakAmplitude(of: file)
            return AudioStreamInfo(
                duration: duration,
                sampleRate: sampleRate,
                channels: file.processingFormat.channelCount,
                formatID: file.fileFormat.streamDescription.pointee.mFormatID,
                frameLength: file.length,
                peakAmplitude: peak,
                byteCount: data.count
            )
        }
    }

    public func peakAmplitude(of data: Data, fileExtension: String) throws -> Float {
        try inspect(data, fileExtension: fileExtension, maxDuration: nil).peakAmplitude
    }

    public func isSilent(
        _ data: Data,
        fileExtension: String,
        threshold: Float = SoundCodec.silencePeakThreshold
    ) throws -> Bool {
        try peakAmplitude(of: data, fileExtension: fileExtension) <= threshold
    }

    public func transcodeNamedReplacement(
        _ imported: Data,
        sourceExtension: String,
        targetExtension: String
    ) throws -> Data {
        let sourceSuffix = sourceExtension.lowercased()
        let targetSuffix = targetExtension.lowercased()
        _ = try inspect(imported, fileExtension: sourceSuffix)
        guard Self.supportedExtensions.contains(targetSuffix) else {
            throw MediaCustomizationError.unsupportedAudioFormat(targetExtension)
        }
        if Self.passthroughOnlyExtensions.contains(targetSuffix) {
            guard sourceSuffix == targetSuffix else {
                throw MediaCustomizationError.unsupportedAudioConversion(
                    source: sourceSuffix,
                    target: targetSuffix
                )
            }
            return imported
        }

        return try withTemporaryDirectory { folder in
            let referenceURL = folder.appendingPathComponent("reference").appendingPathExtension(targetSuffix)
            var settings: [String: Any] = [
                AVSampleRateKey: 44100.0,
                AVNumberOfChannelsKey: 1
            ]
            if targetSuffix == "m4a" {
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                settings[AVEncoderBitRateKey] = 128_000
            } else {
                settings[AVFormatIDKey] = kAudioFormatLinearPCM
                settings[AVLinearPCMBitDepthKey] = 16
                settings[AVLinearPCMIsFloatKey] = false
                settings[AVLinearPCMIsBigEndianKey] = ["aif", "aiff"].contains(targetSuffix)
            }
            try autoreleasepool {
                let writer = try AVAudioFile(
                    forWriting: referenceURL,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                guard let silence = AVAudioPCMBuffer(pcmFormat: writer.processingFormat, frameCapacity: 4410) else {
                    throw MediaCustomizationError.unsupportedAudioFormat(targetSuffix)
                }
                silence.frameLength = 4410
                if let channels = silence.floatChannelData {
                    channels[0].update(repeating: 0, count: Int(silence.frameLength))
                }
                try writer.write(from: silence)
            }
            let referenceData = try Data(contentsOf: referenceURL)
            return try transcodeReplacement(
                imported,
                sourceExtension: sourceSuffix,
                matching: referenceData,
                targetExtension: targetSuffix
            )
        }
    }

    public func transcodeReplacement(
        _ imported: Data,
        sourceExtension: String,
        matching original: Data,
        targetExtension: String
    ) throws -> Data {
        let sourceSuffix = sourceExtension.lowercased()
        let targetSuffix = targetExtension.lowercased()
        _ = try inspect(imported, fileExtension: sourceSuffix)
        _ = try inspect(original, fileExtension: targetSuffix)

        return try withTemporaryDirectory { folder in
            let sourceURL = folder.appendingPathComponent("source").appendingPathExtension(sourceSuffix)
            let referenceURL = folder.appendingPathComponent("reference").appendingPathExtension(targetSuffix)
            let outputURL = folder.appendingPathComponent("output").appendingPathExtension(targetSuffix)
            try imported.write(to: sourceURL)
            try original.write(to: referenceURL)

            let source = try AVAudioFile(forReading: sourceURL)
            let reference = try AVAudioFile(forReading: referenceURL)
            let info = reference.fileFormat.streamDescription.pointee

            if Self.passthroughOnlyExtensions.contains(targetSuffix) {
                let input = source.fileFormat.streamDescription.pointee
                guard input.mFormatID == info.mFormatID,
                      input.mSampleRate == info.mSampleRate,
                      input.mChannelsPerFrame == info.mChannelsPerFrame,
                      sourceSuffix == targetSuffix
                else {
                    throw MediaCustomizationError.unsupportedAudioConversion(
                        source: sourceSuffix,
                        target: targetSuffix
                    )
                }
                return imported
            }

            guard let format = AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: reference.processingFormat.sampleRate,
                channels: reference.processingFormat.channelCount,
                interleaved: false
            ),
                let converter = AVAudioConverter(from: source.processingFormat, to: format),
                let input = AVAudioPCMBuffer(pcmFormat: source.processingFormat, frameCapacity: 8192),
                let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192)
            else {
                throw MediaCustomizationError.unsupportedAudioFormat(targetSuffix)
            }

            try autoreleasepool {
                let writer = try AVAudioFile(
                    forWriting: outputURL,
                    settings: reference.fileFormat.settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                var inputError: Error?
                var total: AVAudioFramePosition = 0

                while true {
                    try Task.checkCancellation()
                    var conversionError: NSError?
                    let status = converter.convert(to: output, error: &conversionError) { requested, result in
                        do {
                            let remaining = source.length - source.framePosition
                            guard remaining > 0 else {
                                result.pointee = .endOfStream
                                return nil
                            }
                            let count = AVAudioFrameCount(
                                min(AVAudioFramePosition(min(requested, input.frameCapacity)), remaining)
                            )
                            try source.read(into: input, frameCount: count)
                            result.pointee = input.frameLength == 0 ? .endOfStream : .haveData
                            return input.frameLength == 0 ? nil : input
                        } catch {
                            inputError = error
                            result.pointee = .endOfStream
                            return nil
                        }
                    }
                    if let inputError { throw inputError }
                    if let conversionError { throw conversionError }
                    if output.frameLength > 0 {
                        try writer.write(from: output)
                        total += AVAudioFramePosition(output.frameLength)
                    }
                    guard Double(total) / format.sampleRate <= Self.maximumDuration + 0.1 else {
                        throw MediaCustomizationError.audioLimitsExceeded("Transcoded audio exceeds 30s limit.")
                    }
                    if status == .endOfStream { break }
                    guard status != .error, output.frameLength > 0 else {
                        throw MediaCustomizationError.unsupportedAudioFormat(targetSuffix)
                    }
                }
            }

            let fm = FileManager()
            let attributes = try fm.attributesOfItem(atPath: outputURL.path)
            guard let size = attributes[.size] as? NSNumber, size.intValue <= Self.maximumFileBytes else {
                throw MediaCustomizationError.audioLimitsExceeded("Transcoded audio exceeds 32 MB limit.")
            }

            let result = try Data(contentsOf: outputURL)
            let outputInfo = try inspect(result, fileExtension: targetSuffix)
            guard outputInfo.formatID == info.mFormatID,
                  outputInfo.sampleRate == info.mSampleRate,
                  outputInfo.channels == info.mChannelsPerFrame
            else {
                throw MediaCustomizationError.unsupportedAudioFormat(targetSuffix)
            }
            return result
        }
    }

    public func generateSilence(like original: Data, fileExtension: String) throws -> Data {
        let suffix = fileExtension.lowercased()
        guard Self.supportedExtensions.contains(suffix) else {
            throw MediaCustomizationError.unsupportedAudioFormat(fileExtension)
        }
        guard !original.isEmpty, original.count <= Self.maximumFileBytes else {
            throw MediaCustomizationError.audioLimitsExceeded("Original audio is empty or exceeds 32 MB.")
        }

        if suffix == "caf", let zeroed = CAFSilence.zeroedPCM(original) {
            let peak = try peakAmplitude(of: zeroed, fileExtension: suffix)
            guard peak <= Self.silencePeakThreshold else {
                throw MediaCustomizationError.audioDecodingFailed("Zeroed CAF peak exceeded threshold.")
            }
            return zeroed
        }

        let (frames, format, settings) = try withTemporaryDirectory { folder -> (AVAudioFramePosition, AVAudioFormat, [String: Any]) in
            let url = folder.appendingPathComponent("original").appendingPathExtension(suffix)
            try original.write(to: url)
            let file = try AVAudioFile(forReading: url)
            return (file.length, file.processingFormat, file.fileFormat.settings)
        }

        guard frames > 0 else {
            throw MediaCustomizationError.audioDecodingFailed("Original audio has zero frames.")
        }

        let silent: Data
        do {
            silent = try renderSilence(
                frames: frames,
                format: format,
                settings: settings,
                fileExtension: suffix
            )
        } catch where suffix == "caf" {
            let pcm16: [String: Any] = [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: format.channelCount,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            silent = try renderSilence(
                frames: frames,
                format: format,
                settings: pcm16,
                fileExtension: suffix
            )
        }

        let peak = try peakAmplitude(of: silent, fileExtension: suffix)
        guard peak <= Self.silencePeakThreshold else {
            throw MediaCustomizationError.audioDecodingFailed("Generated silence peak exceeded threshold.")
        }
        return silent
    }

    private func renderSilence(
        frames: AVAudioFramePosition,
        format: AVAudioFormat,
        settings: [String: Any],
        fileExtension: String
    ) throws -> Data {
        try withTemporaryDirectory { folder in
            let url = folder.appendingPathComponent("silent").appendingPathExtension(fileExtension)
            try autoreleasepool {
                let output = try AVAudioFile(
                    forWriting: url,
                    settings: settings,
                    commonFormat: .pcmFormatFloat32,
                    interleaved: false
                )
                let chunk: AVAudioFrameCount = 4096
                guard let buffer = AVAudioPCMBuffer(pcmFormat: output.processingFormat, frameCapacity: chunk),
                      let channels = buffer.floatChannelData
                else {
                    throw MediaCustomizationError.audioDecodingFailed("Unable to allocate PCM buffer.")
                }
                var remaining = frames
                while remaining > 0 {
                    try Task.checkCancellation()
                    let count = AVAudioFrameCount(min(AVAudioFramePosition(chunk), remaining))
                    buffer.frameLength = count
                    for channel in 0..<Int(output.processingFormat.channelCount) {
                        channels[channel].update(repeating: 0, count: Int(count))
                    }
                    try output.write(from: buffer)
                    remaining -= AVAudioFramePosition(count)
                }
            }
            return try Data(contentsOf: url)
        }
    }

    private static func decodePeakAmplitude(of file: AVAudioFile) throws -> Float {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096) else {
            throw MediaCustomizationError.audioDecodingFailed("Unable to allocate peak analysis buffer.")
        }
        var peak: Float = 0
        file.framePosition = 0
        while file.framePosition < file.length {
            try Task.checkCancellation()
            try file.read(into: buffer)
            guard buffer.frameLength > 0, let channels = buffer.floatChannelData else { break }
            let channelCount = Int(file.processingFormat.channelCount)
            let frames = Int(buffer.frameLength)
            for channel in 0..<channelCount {
                let samples = channels[channel]
                for index in 0..<frames {
                    let magnitude = abs(samples[index])
                    if magnitude > peak {
                        peak = magnitude
                    }
                }
            }
        }
        return peak
    }

    private func withTemporaryDirectory<T>(_ body: (URL) throws -> T) throws -> T {
        let fm = FileManager()
        let folder = fm.temporaryDirectory.appendingPathComponent(
            "Osmium-Audio-\(UUID().uuidString)",
            isDirectory: true
        )
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        return try body(folder)
    }
}

public enum CAFSilence {
    public static func zeroedPCM(_ data: Data) -> Data? {
        var bytes = [UInt8](data)
        guard bytes.count >= 8, String(decoding: bytes[0..<4], as: UTF8.self) == "caff" else {
            return nil
        }

        func fourCC(_ offset: Int) -> String {
            String(decoding: bytes[offset..<(offset + 4)], as: UTF8.self)
        }

        func int64(_ offset: Int) -> Int64 {
            Int64(bitPattern: bytes[offset..<(offset + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) })
        }

        var isPCM = false
        var offset = 8
        while offset + 12 <= bytes.count {
            let type = fourCC(offset)
            let size = int64(offset + 4)
            let body = offset + 12
            switch type {
            case "desc":
                guard body + 32 <= bytes.count else { return nil }
                isPCM = fourCC(body + 8) == "lpcm"
            case "data":
                guard isPCM else { return nil }
                let start = body + 4
                let end = size < 0 ? bytes.count : min(bytes.count, body + Int(size))
                guard start <= end else { return nil }
                for index in start..<end {
                    bytes[index] = 0
                }
                return Data(bytes)
            default:
                break
            }
            guard size >= 0 else { return nil }
            offset = body + Int(size)
        }
        return nil
    }
}
