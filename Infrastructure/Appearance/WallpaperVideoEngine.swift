// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltX/WallpaperVideos.swift) and Pocket Poster (leminlimez/Pocket-Poster, GPL-3.0).
// Provides static & video CollectionsPoster descriptor generation with strict duration, frame-rate,
// pixel-size, and frame-count boundaries, feeding directly into WallpaperPackageEngine.
import AVFoundation
import CoreImage
import Darwin
import Foundation
import ImageIO
import ObjectiveC.runtime
import UniformTypeIdentifiers

public enum EmbeddedVideoCAMLTemplate {
    public static let wallpaperSubdir = "versions/1/contents/9183.Custom-810w-1080h@2x~ipad.wallpaper"
    public static let backgroundCASubdir = "9183.Custom_Background-810w-1080h@2x~ipad.ca"
    public static let floatingCASubdir = "9183.Custom_Floating-810w-1080h@2x~ipad.ca"

    // Exact binary plist from GestaltX/Resources/VideoCAML/providerInfo.plist
    private static let providerInfoBase64 =
        "YnBsaXN0MDDUAQIDBAUGBwpYJHZlcnNpb25ZJGFyY2hpdmVyVCR0b3BYJG9iamVjdHMSAAGGoF8QD05TS2V5ZWRBcmNoaXZlctEICVRyb290gAGmCwwVFhogVSRudWxs0w0ODxASFFdOUy5rZXlzWk5TLm9iamVjdHNWJGNsYXNzoRGAAqETgAOABV8QHGtDb25maWd1cmF0aW9uTGFzdFVzZURhdGVLZXnSFw8YGVdOUy50aW1lI0HGwARI1HUUgATSGxwdHlokY2xhc3NuYW1lWCRjbGFzc2VzVk5TRGF0ZaIdH1hOU09iamVjdNIbHCEiXxATTlNNdXRhYmxlRGljdGlvbmFyeaMjJB9fEBNOU011dGFibGVEaWN0aW9uYXJ5XE5TRGljdGlvbmFyeQAIABEAGgAkACkAMgA3AEkATABRAFMAWgBgAGcAbwB6AIEAgwCFAIcAiQCLAKoArwC3AMAAwgDHANIA2wDiAOUA7gDzAQkBDQEjAAAAAAAAAgEAAAAAAAAAJQAAAAAAAAAAAAAAAAAAATA="

    public static func materialize(into descriptorURL: URL) throws {
        let fm = FileManager()
        let contentsDir = descriptorURL.appendingPathComponent("versions/1/contents", isDirectory: true)
        let wallpaperDir = descriptorURL.appendingPathComponent(wallpaperSubdir, isDirectory: true)
        let floatingDir = wallpaperDir.appendingPathComponent(floatingCASubdir, isDirectory: true)
        try fm.createDirectory(at: floatingDir, withIntermediateDirectories: true)

        try Data("9183".utf8).write(
            to: descriptorURL.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier"),
            options: .atomic
        )
        try Data("PRPosterRoleLockScreen".utf8).write(
            to: descriptorURL.appendingPathComponent("com.apple.posterkit.role.identifier"),
            options: .atomic
        )
        guard let providerInfoData = Data(base64Encoded: providerInfoBase64) else {
            throw AppearanceError.videoTemplateMissing
        }
        try providerInfoData.write(
            to: descriptorURL.appendingPathComponent("providerInfo.plist"),
            options: .atomic
        )

        let userInfoXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>posterEnvironmentOverrides</key>
\t<data>
\te30=
\t</data>
\t<key>wallpaperRepresentingFileName</key>
\t<string>9183.Custom-810w-1080h@2x~ipad.wallpaper</string>
\t<key>wallpaperRepresentingIdentifier</key>
\t<string>9999</string>
</dict>
</plist>
"""
        try Data(userInfoXML.utf8).write(
            to: contentsDir.appendingPathComponent("com.apple.posterkit.provider.contents.userInfo"),
            options: .atomic
        )

        let wallpaperPlistXML = """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>appearanceAware</key>
\t<true/>
\t<key>assets</key>
\t<dict>
\t\t<key>lockAndHome</key>
\t\t<dict>
\t\t\t<key>default</key>
\t\t\t<dict>
\t\t\t\t<key>backgroundAnimationFileName</key>
\t\t\t\t<string>9183.Custom_Background-810w-1080h@2x~ipad.ca</string>
\t\t\t\t<key>floatingAnimationFileNameKey</key>
\t\t\t\t<string>9183.Custom_Floating-810w-1080h@2x~ipad.ca</string>
\t\t\t\t<key>identifier</key>
\t\t\t\t<integer>9183</integer>
\t\t\t\t<key>name</key>
\t\t\t\t<string>Chip</string>
\t\t\t\t<key>type</key>
\t\t\t\t<string>LayeredAnimation</string>
\t\t\t</dict>
\t\t</dict>
\t</dict>
\t<key>contentVersion</key>
\t<real>2.01</real>
\t<key>family</key>
\t<string>Chip</string>
\t<key>identifier</key>
\t<integer>9183</integer>
\t<key>logicalScreenClass</key>
\t<string>810w-1080h@2x~ipad</string>
\t<key>name</key>
\t<string>Chip</string>
\t<key>preferredProminentColor</key>
\t<dict>
\t\t<key>dark</key>
\t\t<string>#00000</string>
\t\t<key>default</key>
\t\t<string>#FFFFFF</string>
\t</dict>
\t<key>version</key>
\t<integer>1</integer>
</dict>
</plist>
"""
        try Data(wallpaperPlistXML.utf8).write(
            to: wallpaperDir.appendingPathComponent("Wallpaper.plist"),
            options: .atomic
        )

        let floatingIndexXML = WallpaperVideoEngine.indexXML(width: 3176, height: 3176, resizesToView: false, scalesToFit: false)
        try Data(floatingIndexXML.utf8).write(
            to: floatingDir.appendingPathComponent("index.xml"),
            options: .atomic
        )

        let floatingMainCAML = """
<?xml version="1.0" encoding="UTF-8"?>

<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
  <CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 3176 3176" contentsFormat="RGBA8" cornerCurve="circular" hidden="0" name="_BACKGROUND" position="1588 1588">
    <sublayers>
      <CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" anchorPoint="0 0" bounds="0 0 0 0" contentsFormat="RGBA8" cornerCurve="circular" name="_CENTER_BACKGROUND" position="1588 1588"/>
    </sublayers>
    <states>
      <LKState name="Locked"><elements/></LKState>
      <LKState name="Unlock"><elements/></LKState>
      <LKState name="Sleep"><elements/></LKState>
    </states>
    <stateTransitions>
      <LKStateTransition fromState="*" toState="Unlock"><elements/></LKStateTransition>
      <LKStateTransition fromState="Unlock" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Locked"><elements/></LKStateTransition>
      <LKStateTransition fromState="Locked" toState="*"><elements/></LKStateTransition>
      <LKStateTransition fromState="*" toState="Sleep"><elements/></LKStateTransition>
      <LKStateTransition fromState="Sleep" toState="*"><elements/></LKStateTransition>
    </stateTransitions>
  </CALayer>
</caml>
"""
        try Data(floatingMainCAML.utf8).write(
            to: floatingDir.appendingPathComponent("main.caml"),
            options: .atomic
        )
    }
}

public enum WallpaperVideoEngine {
    public static func finitePositiveSeconds(_ time: CMTime) -> Double? {
        guard time.isNumeric else { return nil }
        let seconds = time.seconds
        guard seconds.isFinite, seconds > 0 else { return nil }
        return seconds
    }

    /// Prefers asset duration; if indefinite, NaN, or non-positive, falls back to the video track's timeRange.
    public static func duration(of url: URL) async throws -> Double {
        let asset = AVURLAsset(url: url)
        if let seconds = finitePositiveSeconds(try await asset.load(.duration)) {
            return seconds
        }
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw AppearanceError.videoUnreadable("No video track found.")
        }
        if let seconds = finitePositiveSeconds(try await track.load(.timeRange).duration) {
            return seconds
        }
        throw AppearanceError.videoUnreadable("Video duration is non-finite or non-positive.")
    }

    public static func validateBatch(_ specs: [WallpaperVideoSpec], bounds: WallpaperVideoBounds = WallpaperVideoBounds()) throws {
        try bounds.validateBatchCount(specs.count)
        for spec in specs {
            try bounds.validateDuration(spec.duration)
        }
    }

    /// Generates a CollectionsPoster video wallpaper descriptor directory inside `descriptorsDirectory`.
    /// Enforces `WallpaperVideoBounds` (default 12s or extended 60s, max 30 fps, max 2796 px, max 1860 frames).
    public static func makeVideoDescriptor(
        from videoURL: URL,
        autoReverses: Bool,
        bounds: WallpaperVideoBounds = WallpaperVideoBounds(),
        in descriptorsDirectory: URL,
        templateURL: URL? = nil,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> URL {
        let fm = FileManager()
        let asset = AVURLAsset(url: videoURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw AppearanceError.videoUnreadable("No video track found.")
        }
        let (naturalSize, transform, nominalRate) = try await track.load(.naturalSize, .preferredTransform, .nominalFrameRate)
        let videoDuration = try await duration(of: videoURL)
        let (frameRate, expectedFrames) = try bounds.validateFrameBudget(
            duration: videoDuration,
            sourceFrameRate: Double(nominalRate)
        )

        let orientation = orientation(for: transform)
        let rotatedSize = naturalSize.applying(transform)
        let canvas = WallpaperVideoBounds.clampedCanvasSize(for: rotatedSize)

        let descriptor = descriptorsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: descriptor)
            }
        }
        try prepareTemplate(templateURL: templateURL, into: descriptor)

        let wallpaperDir = descriptor.appendingPathComponent(EmbeddedVideoCAMLTemplate.wallpaperSubdir, isDirectory: true)
        let caDir = wallpaperDir.appendingPathComponent(EmbeddedVideoCAMLTemplate.backgroundCASubdir, isDirectory: true)
        let assetsDir = caDir.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw AppearanceError.videoUnreadable(reader.error?.localizedDescription ?? "AVAssetReader failed to start.")
        }

        let context = CIContext(options: [.cacheIntermediates: false])
        let interval = 1.0 / frameRate
        var nextTime = -Double.infinity
        var valuesXML = ""
        var frameCount = 0

        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let pts = CMSampleBufferGetPresentationTimeStamp(sample).seconds
            if pts.isFinite, pts + 0.001 < nextTime { continue }
            nextTime = (pts.isFinite ? pts : 0) + interval
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            if frameCount >= WallpaperVideoBounds.maxFrameCount { break }
            try autoreleasepool {
                var ciImage = CIImage(cvPixelBuffer: pixelBuffer).oriented(orientation)
                if canvas.scale < 1 {
                    ciImage = ciImage.transformed(by: CGAffineTransform(scaleX: canvas.scale, y: canvas.scale))
                }
                guard let cgImage = context.createCGImage(ciImage, from: ciImage.extent) else { return }
                let fileName = "\(frameCount).jpg"
                try encodeJPEG(cgImage).write(to: assetsDir.appendingPathComponent(fileName), options: .atomic)
                valuesXML += "\t\t\t<CGImage src=\"assets/\(fileName)\"/>\n"
                frameCount += 1
            }
            progress?(frameCount, expectedFrames)
        }

        if reader.status == .failed {
            throw AppearanceError.videoUnreadable(reader.error?.localizedDescription ?? "AVAssetReader failed mid-stream.")
        }
        guard frameCount > 0 else {
            throw AppearanceError.videoUnreadable("No frames could be decoded from video.")
        }

        let animationDuration = Double(frameCount) / frameRate
        let caml = buildAnimatedCAML(
            width: canvas.width,
            height: canvas.height,
            duration: animationDuration,
            autoReverses: autoReverses,
            valuesXML: valuesXML
        )
        try Data(caml.utf8).write(to: caDir.appendingPathComponent("main.caml"), options: .atomic)
        try Data(indexXML(width: canvas.width, height: canvas.height).utf8).write(
            to: caDir.appendingPathComponent("index.xml"),
            options: .atomic
        )
        succeeded = true
        return descriptor
    }

    /// Generates a CollectionsPoster static wallpaper descriptor directory from validated image data
    /// (enforcing max file size and max pixel dimension bounds), ready for `WallpaperPackageEngine`.
    public static func makeStaticDescriptor(
        from imageData: Data,
        in descriptorsDirectory: URL,
        templateURL: URL? = nil
    ) throws -> URL {
        guard !imageData.isEmpty else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }
        guard imageData.count <= CustomizationFiles.maximumFile else {
            throw AppearanceError.sizeLimitExceeded(limit: CustomizationFiles.maximumFile, actual: imageData.count)
        }
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(WallpaperVideoBounds.maxPixelLength)
              ] as CFDictionary) else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }

        let fm = FileManager()
        let descriptor = descriptorsDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: descriptor)
            }
        }
        try prepareTemplate(templateURL: templateURL, into: descriptor)

        let wallpaperDir = descriptor.appendingPathComponent(EmbeddedVideoCAMLTemplate.wallpaperSubdir, isDirectory: true)
        let caDir = wallpaperDir.appendingPathComponent(EmbeddedVideoCAMLTemplate.backgroundCASubdir, isDirectory: true)
        let assetsDir = caDir.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: assetsDir, withIntermediateDirectories: true)

        let jpegData = try encodeJPEG(cgImage, quality: 0.9)
        try jpegData.write(to: assetsDir.appendingPathComponent("0.jpg"), options: .atomic)

        let width = cgImage.width
        let height = cgImage.height
        let staticCAML = """
<?xml version="1.0" encoding="UTF-8"?>

<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
<CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" hidden="0" name="_FLOATING" position="\(width / 2) \(height / 2)">
<sublayers>
<CATransformLayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" allowsHitTesting="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" name="Chip" position="\(width / 2) \(height / 2)">
<sublayers>
<CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" name="CALayer1" position="\(width / 2) \(height / 2)">
<contents type="CGImage" src="assets/0.jpg"/>
</CALayer>
</sublayers>
</CATransformLayer>
</sublayers>
<states>
  <LKState name="Locked"><elements/></LKState>
  <LKState name="Unlock"><elements/></LKState>
  <LKState name="Sleep"><elements/></LKState>
</states>
<stateTransitions>
  <LKStateTransition fromState="*" toState="Unlock"><elements/></LKStateTransition>
  <LKStateTransition fromState="Unlock" toState="*"><elements/></LKStateTransition>
  <LKStateTransition fromState="*" toState="Locked"><elements/></LKStateTransition>
  <LKStateTransition fromState="Locked" toState="*"><elements/></LKStateTransition>
  <LKStateTransition fromState="*" toState="Sleep"><elements/></LKStateTransition>
  <LKStateTransition fromState="Sleep" toState="*"><elements/></LKStateTransition>
</stateTransitions>
</CALayer>
</caml>
"""
        try Data(staticCAML.utf8).write(to: caDir.appendingPathComponent("main.caml"), options: .atomic)
        try Data(indexXML(width: width, height: height).utf8).write(
            to: caDir.appendingPathComponent("index.xml"),
            options: .atomic
        )
        succeeded = true
        return descriptor
    }

    // MARK: - Helpers

    private static func prepareTemplate(templateURL: URL?, into descriptor: URL) throws {
        let fm = FileManager()
        if let templateURL {
            guard (try? templateURL.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                throw AppearanceError.videoTemplateMissing
            }
            try fm.createDirectory(at: descriptor.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: templateURL, to: descriptor)
        } else {
            try EmbeddedVideoCAMLTemplate.materialize(into: descriptor)
        }
    }

    private static func orientation(for transform: CGAffineTransform) -> CGImagePropertyOrientation {
        let degrees = Int((atan2(transform.b, transform.a) * 180 / .pi).rounded())
        switch (degrees + 360) % 360 {
        case 90: return .right
        case 180: return .down
        case 270: return .left
        default: return .up
        }
    }

    private static func encodeJPEG(_ image: CGImage, quality: Double = 0.7) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw AppearanceError.videoUnreadable("Unable to create JPEG destination.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw AppearanceError.videoUnreadable("Failed to finalize JPEG frame.")
        }
        return data as Data
    }

    private static func buildAnimatedCAML(
        width: Int,
        height: Int,
        duration: Double,
        autoReverses: Bool,
        valuesXML: String
    ) -> String {
        """
<?xml version="1.0" encoding="UTF-8"?>

<caml xmlns="http://www.apple.com/CoreAnimation/1.0">
<CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" hidden="0" name="_FLOATING" position="\(width / 2) \(height / 2)">
<sublayers>
<CATransformLayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" allowsHitTesting="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" name="Chip" position="\(width / 2) \(height / 2)">
<sublayers>
<CALayer allowsEdgeAntialiasing="1" allowsGroupOpacity="1" bounds="0 0 \(width) \(height)" contentsFormat="RGBA8" cornerCurve="circular" name="CALayer1" position="\(width / 2) \(height / 2)">
<contents type="CGImage" src="assets/0.jpg"/>
<animations>
<animation type="CAKeyframeAnimation" calculationMode="linear" keyPath="contents" beginTime="1e-100" duration="\(duration)" removedOnCompletion="0" repeatCount="inf" repeatDuration="0" speed="1" timeOffset="0" autoreverses="\(autoReverses ? 1 : 0)">
<values>
\(valuesXML)        </values>
        </animation>
      </animations>
    </CALayer>
  </sublayers>
    </CATransformLayer>
  </sublayers>
  <states>
    <LKState name="Locked"><elements/></LKState>
    <LKState name="Unlock"><elements/></LKState>
    <LKState name="Sleep"><elements/></LKState>
  </states>
  <stateTransitions>
    <LKStateTransition fromState="*" toState="Unlock"><elements/></LKStateTransition>
    <LKStateTransition fromState="Unlock" toState="*"><elements/></LKStateTransition>
    <LKStateTransition fromState="*" toState="Locked"><elements/></LKStateTransition>
    <LKStateTransition fromState="Locked" toState="*"><elements/></LKStateTransition>
    <LKStateTransition fromState="*" toState="Sleep"><elements/></LKStateTransition>
    <LKStateTransition fromState="Sleep" toState="*"><elements/></LKStateTransition>
  </stateTransitions>
</CALayer>
</caml>
"""
    }

    static func indexXML(
        width: Int,
        height: Int,
        resizesToView: Bool = true,
        scalesToFit: Bool = true
    ) -> String {
        """
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>assetManifest</key>
    <string>assetManifest.caml</string>
    <key>documentHeight</key>
    <real>\(height)</real>
    <key>documentResizesToView</key>
    <\(resizesToView ? "true" : "false")/>
    <key>documentWidth</key>
    <real>\(width)</real>
    <key>dynamicGuidesEnabled</key>
    <true/>
    <key>geometryFlipped</key>
    <false/>
    <key>guidesEnabled</key>
    <true/>
    <key>interactiveMouseEventsEnabled</key>
    <true/>
    <key>interactiveShowsCursor</key>
    <true/>
    <key>interactiveTouchEventsEnabled</key>
    <false/>
    <key>loopEnd</key>
    <real>0.0</real>
    <key>loopStart</key>
    <real>0.0</real>
    <key>loopingEnabled</key>
    <false/>
    <key>multitouchDisablesMouse</key>
    <false/>
    <key>multitouchEnabled</key>
    <false/>
    <key>presentationMouseEventsEnabled</key>
    <true/>
    <key>presentationShowsCursor</key>
    <true/>
    <key>presentationTouchEventsEnabled</key>
    <false/>
    <key>rootDocument</key>
    <string>main.caml</string>
    <key>savesWindowFrame</key>
    <false/>
    <key>scalesToFitInPlayer</key>
    <\(scalesToFit ? "true" : "false")/>
    <key>showsTouches</key>
    <true/>
    <key>snappingEnabled</key>
    <true/>
    <key>timelineMarkers</key>
    <string>[(null)]</string>
    <key>touchesColor</key>
    <string>1 1 0 0.8</string>
    <key>unitsInPixelsInPlayer</key>
    <true/>
</dict>
</plist>
"""
    }
}

/// Re-applies the current system language via `IPSettingsUtilities setLanguage:` to prompt PosterBoard
/// to rebuild its wallpaper collections (ported from GestaltX / Pocket Poster).
public enum PosterCollectionsResetter {
    public static func currentLanguage() -> String? {
        UserDefaults.standard.stringArray(forKey: "AppleLanguages")?.first ?? Locale.preferredLanguages.first
    }

    public static func reset(language: String) -> Bool {
        if objc_getClass("IPSettingsUtilities") == nil {
            _ = dlopen("/System/Library/PrivateFrameworks/InternationalSupport.framework/InternationalSupport", RTLD_NOW)
        }
        guard let cls: AnyClass = objc_getClass("IPSettingsUtilities") as? AnyClass else { return false }
        let selector = NSSelectorFromString("setLanguage:")
        guard let method = class_getClassMethod(cls, selector) else { return false }
        typealias SetLanguageFn = @convention(c) (AnyClass, Selector, NSString) -> Void
        let fn = unsafeBitCast(method_getImplementation(method), to: SetLanguageFn.self)
        fn(cls, selector, language as NSString)
        return true
    }
}
