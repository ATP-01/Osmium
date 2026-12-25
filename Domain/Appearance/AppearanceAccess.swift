// SPDX-License-Identifier: GPL-3.0-only
import Foundation

public enum AppearanceSystemLocation: Sendable, Hashable {
    case springBoard
    case webClips
    case posterBoardContainer
    case carPlayWallpaperCache
    case custom(String)

    public var identifier: String {
        switch self {
        case .springBoard:
            return "system:springboard"
        case .webClips:
            return "system:webclips"
        case .posterBoardContainer:
            return "container:com.apple.PosterBoard"
        case .carPlayWallpaperCache:
            return "cache:com.apple.CarPlayWallpaper"
        case .custom(let id):
            return "custom:\(id)"
        }
    }
}

/// Caller-supplied authorization boundary for accessing system locations.
/// Appearance engines never bypass sandbox checks or construct privileged paths directly;
/// callers pass an authorized root URL (backed by a SystemAccess lease on device or a temp root in tests).
public protocol AppearanceLocationAuthorizer: Sendable {
    func withAuthorizedRoot<T: Sendable>(
        for location: AppearanceSystemLocation,
        operation: @Sendable (URL) async throws -> T
    ) async throws -> T
}

public enum AppearanceAssetIDs {
    /// Shared lock & version asset ID for SpringBoard IconState mutations across
    /// both Home Screen Layout Organizer and Icon Theme Engine.
    public static let springBoardLayout = "appearance:springboard:layout"
    public static let springBoardDesiredLayout = "appearance:springboard:desired-layout"
    public static let iconThemeCatalog = "appearance:icon-theme:catalog"

    public static func iconThemeWebClip(bundleID: String) -> String {
        "appearance:icon-theme:\(bundleID)"
    }

    public static func wallpaperPack(id: UUID) -> String {
        "appearance:wallpaper:pack:\(id.uuidString)"
    }

    public static func posterBoardDefaults(deviceID: String) -> String {
        "appearance:wallpaper:posterboard-defaults:\(deviceID)"
    }

    public static func carPlaySlot(fileName: String) -> String {
        "appearance:carplay:slot:\(fileName)"
    }
}

/// Composes Osmium's durable blob, version, journal, and optional task-lock coordination
/// services for every Appearance engine.
public struct AppearancePersistence: Sendable {
    public let blobStore: any BlobStoreProtocol
    public let versionStore: any VersionStoreProtocol
    public let journalStore: any JournalStoreProtocol
    public let coordinator: TaskCoordinator?
    public let deviceID: String

    public init(
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        journalStore: any JournalStoreProtocol,
        coordinator: TaskCoordinator? = nil,
        deviceID: String = "local-device"
    ) {
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.journalStore = journalStore
        self.coordinator = coordinator
        self.deviceID = deviceID
    }
}
