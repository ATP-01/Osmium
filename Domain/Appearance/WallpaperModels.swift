// SPDX-License-Identifier: GPL-3.0-only
import CoreGraphics
import Foundation

public enum WallpaperProvider: String, Codable, Sendable, Hashable, CaseIterable {
    case collections
    case mercury
    case video

    public var identifiers: [String] {
        switch self {
        case .collections:
            return ["com.apple.WallpaperKit.CollectionsPoster", "com.apple.Posters.CollectionsPosterApp"]
        case .mercury:
            return ["com.apple.MercuryPoster"]
        case .video:
            return ["com.apple.PhotosUIPrivate.PhotosPosterProvider"]
        }
    }
}

public struct WallpaperDescriptor: Codable, Sendable, Hashable {
    public var folder: String
    public var provider: WallpaperProvider

    public init(folder: String, provider: WallpaperProvider) {
        self.folder = folder
        self.provider = provider
    }
}

public struct WallpaperInstallation: Codable, Sendable, Hashable {
    public var relative: String
    public var files: [String: String]
    public var committed: Bool

    public init(relative: String, files: [String: String], committed: Bool = false) {
        self.relative = relative
        self.files = files
        self.committed = committed
    }
}

public struct WallpaperPack: Identifiable, Codable, Sendable, Hashable {
    public var id: UUID
    public var name: String
    public var descriptors: [WallpaperDescriptor]
    public var preview: String?
    public var installations: [WallpaperInstallation]
    public var installedDevice: String?

    public var isApplied: Bool { !installations.isEmpty }

    public init(
        id: UUID = UUID(),
        name: String,
        descriptors: [WallpaperDescriptor],
        preview: String? = nil,
        installations: [WallpaperInstallation] = [],
        installedDevice: String? = nil
    ) {
        self.id = id
        self.name = name
        self.descriptors = descriptors
        self.preview = preview
        self.installations = installations
        self.installedDevice = installedDevice
    }
}

public struct WallpaperVideoSpec: Identifiable, Sendable, Equatable {
    public let id: UUID
    public let url: URL
    public let duration: Double
    public var autoReverses: Bool

    public init(id: UUID = UUID(), url: URL, duration: Double, autoReverses: Bool = false) {
        self.id = id
        self.url = url
        self.duration = duration
        self.autoReverses = autoReverses
    }
}

public struct WallpaperVideoBounds: Sendable, Hashable {
    public static let defaultMaxDuration: Double = 12.0
    public static let extendedMaxDuration: Double = 60.0
    public static let maxVideosPerBatch: Int = 5
    public static let maxFrameRate: Double = 30.0
    public static let maxPixelLength: CGFloat = 2796
    /// Keeps total generated files well under CustomizationFiles.tree's 4,000-file cap.
    public static let maxFrameCount: Int = Int(extendedMaxDuration * maxFrameRate) + 60

    public let ignoreTwelveSecondLimit: Bool

    public var effectiveMaxDuration: Double {
        ignoreTwelveSecondLimit ? Self.extendedMaxDuration : Self.defaultMaxDuration
    }

    public init(ignoreTwelveSecondLimit: Bool = false) {
        self.ignoreTwelveSecondLimit = ignoreTwelveSecondLimit
    }

    public func validateBatchCount(_ count: Int) throws {
        guard count > 0 else {
            throw AppearanceError.emptyBatch
        }
        guard count <= Self.maxVideosPerBatch else {
            throw AppearanceError.videoCountLimitExceeded(limit: Self.maxVideosPerBatch, actual: count)
        }
    }

    public func validateDuration(_ seconds: Double) throws {
        guard seconds.isFinite, seconds > 0, seconds <= effectiveMaxDuration else {
            throw AppearanceError.videoDurationOutOfBounds(duration: seconds, limit: effectiveMaxDuration)
        }
    }

    public func validateFrameBudget(
        duration: Double,
        sourceFrameRate: Double
    ) throws -> (frameRate: Double, expectedFrames: Int) {
        try validateDuration(duration)
        let effectiveSourceRate = (sourceFrameRate.isFinite && sourceFrameRate > 0) ? sourceFrameRate : Self.maxFrameRate
        let clampedRate = min(effectiveSourceRate, Self.maxFrameRate)
        let expected = max(1, Int((duration * clampedRate).rounded(.towardZero)))
        guard expected <= Self.maxFrameCount else {
            throw AppearanceError.videoFrameCountLimitExceeded(limit: Self.maxFrameCount, actual: expected)
        }
        return (clampedRate, expected)
    }

    public static func clampedCanvasSize(for naturalSize: CGSize) -> (width: Int, height: Int, scale: CGFloat) {
        let absWidth = abs(naturalSize.width)
        let absHeight = abs(naturalSize.height)
        let longest = max(absWidth, absHeight, 1)
        let scale = min(1, maxPixelLength / longest)
        let width = max(1, Int((absWidth * scale).rounded()))
        let height = max(1, Int((absHeight * scale).rounded()))
        return (width, height, scale)
    }
}

public struct WallpaperApplyReceipt: Sendable, Hashable {
    public let pack: WallpaperPack
    public let installedRelatives: [String]
    public let posterBoardRefreshed: Bool
    public let transactionID: UUID
    public let committedVersionID: UUID

    public init(
        pack: WallpaperPack,
        installedRelatives: [String],
        posterBoardRefreshed: Bool,
        transactionID: UUID,
        committedVersionID: UUID
    ) {
        self.pack = pack
        self.installedRelatives = installedRelatives
        self.posterBoardRefreshed = posterBoardRefreshed
        self.transactionID = transactionID
        self.committedVersionID = committedVersionID
    }
}

public protocol WallpaperPackageEngineProtocol: Sendable {
    func listWallpapers() async throws -> [WallpaperPack]
    func importWallpaperArchive(at sourceURL: URL, id: UUID) async throws -> [WallpaperPack]
    func importGeneratedDescriptorDirectory(at directoryURL: URL, name: String, id: UUID) async throws -> [WallpaperPack]
    func wallpaperPreview(id: UUID) async throws -> Data?
    func applyWallpaper(id: UUID) async throws -> WallpaperApplyReceipt
    func removeWallpaper(id: UUID) async throws -> [WallpaperPack]
    func deleteImportedWallpaper(id: UUID) async throws
    func hasRestorableWallpapers() async throws -> Bool
    func restoreOriginalWallpapers() async throws -> [WallpaperPack]
}
