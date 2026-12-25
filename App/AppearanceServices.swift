// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Narrow injection seam for the production SystemAccess-backed appearance authorizer.
///
/// The Appearance engines only ever see `AppearanceLocationAuthorizer`, so the host resolves
/// each `AppearanceSystemLocation` to an authorized root URL and hands the resolver over here.
/// `SystemAccess` itself is deliberately not widened: when no authorizer is supplied the
/// Personalization modules fail explicitly and keep the user's draft instead of writing to
/// Documents or any other sandbox substitute.
public protocol AppearanceAuthorizationProvider: Sendable {
    func appearanceAuthorizer() -> (any AppearanceLocationAuthorizer)?
}

/// Fault-injection seams for engine writes and page-level independent rereads.
public struct AppearanceServiceHooks: Sendable {
    public var beforeLayoutWrite: (@Sendable (String) throws -> Void)?
    public var beforeIconLayoutWrite: (@Sendable (String) throws -> Void)?
    public var beforeCarPlaySlotWrite: (@Sendable (String, Int) throws -> Void)?
    public var beforeCarPlayReread: (@Sendable (String) throws -> Void)?

    public init(
        beforeLayoutWrite: (@Sendable (String) throws -> Void)? = nil,
        beforeIconLayoutWrite: (@Sendable (String) throws -> Void)? = nil,
        beforeCarPlaySlotWrite: (@Sendable (String, Int) throws -> Void)? = nil,
        beforeCarPlayReread: (@Sendable (String) throws -> Void)? = nil
    ) {
        self.beforeLayoutWrite = beforeLayoutWrite
        self.beforeIconLayoutWrite = beforeIconLayoutWrite
        self.beforeCarPlaySlotWrite = beforeCarPlaySlotWrite
        self.beforeCarPlayReread = beforeCarPlayReread
    }
}

/// Composition layer for Home Screen & Icons and Wallpapers & CarPlay.
///
/// Every engine reuses AppContainer's blob, version, journal stores and task coordinator, so
/// Appearance writes land in the same persistence records as the rest of Osmium.
public struct AppearanceServices: Sendable {
    public let authorizer: any AppearanceLocationAuthorizer
    public let persistence: AppearancePersistence
    public let storageDirectory: URL
    public let layout: LayoutRepository
    public let iconTheme: IconThemeEngine
    public let wallpapers: WallpaperPackageEngine
    public let carPlay: CarPlaySlotEngine
    private let beforeCarPlayReread: (@Sendable (String) throws -> Void)?

    public init(
        authorizer: any AppearanceLocationAuthorizer,
        paths: StoragePaths,
        blobStore: any BlobStoreProtocol,
        versionStore: any VersionStoreProtocol,
        journalStore: any JournalStoreProtocol,
        coordinator: TaskCoordinator? = nil,
        deviceID: String = "local-device",
        hooks: AppearanceServiceHooks = AppearanceServiceHooks(),
        carPlayUsesSystemCodec: Bool = true
    ) {
        let root = paths.rootDirectory.appendingPathComponent("Appearance", isDirectory: true)
        let fm = FileManager()
        for directory in [
            root,
            root.appendingPathComponent("Layout", isDirectory: true),
            root.appendingPathComponent("IconTheme", isDirectory: true),
            root.appendingPathComponent("Wallpaper", isDirectory: true),
            root.appendingPathComponent("CarPlay", isDirectory: true)
        ] {
            try? fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }

        let persistence = AppearancePersistence(
            blobStore: blobStore,
            versionStore: versionStore,
            journalStore: journalStore,
            coordinator: coordinator,
            deviceID: deviceID
        )
        self.authorizer = authorizer
        self.persistence = persistence
        self.storageDirectory = root
        self.beforeCarPlayReread = hooks.beforeCarPlayReread
        self.layout = LayoutRepository(
            authorizer: authorizer,
            storageDirectory: root.appendingPathComponent("Layout", isDirectory: true),
            persistence: persistence,
            beforeWriteHook: hooks.beforeLayoutWrite
        )
        self.iconTheme = IconThemeEngine(
            authorizer: authorizer,
            storageDirectory: root.appendingPathComponent("IconTheme", isDirectory: true),
            persistence: persistence,
            beforeLayoutWriteHook: hooks.beforeIconLayoutWrite
        )
        self.wallpapers = WallpaperPackageEngine(
            authorizer: authorizer,
            storageDirectory: root.appendingPathComponent("Wallpaper", isDirectory: true),
            persistence: persistence
        )
        self.carPlay = CarPlaySlotEngine(
            authorizer: authorizer,
            storageDirectory: root.appendingPathComponent("CarPlay", isDirectory: true),
            persistence: persistence,
            useSystemCodec: carPlayUsesSystemCodec,
            beforeSlotWriteHook: hooks.beforeCarPlaySlotWrite
        )
    }

    // MARK: - Independent Reread

    /// Reads `IconState.plist` straight from the authorized root after a commit.
    /// Used by the page layer so a success message is never based on the writer's own claim.
    public func rereadSpringBoardIconStateDigest() async throws -> String {
        try await authorizer.withAuthorizedRoot(for: .springBoard) { root in
            let url = root.appendingPathComponent("IconState.plist")
            guard let data = try AppearanceFileIO.readOptional(at: url), !data.isEmpty else {
                throw AppearanceError.ioFailed("IconState.plist not found.")
            }
            _ = try AppearanceFileIO.readPlistDictionary(data, at: url)
            return AppearanceFileIO.sha256Hex(data)
        }
    }

    public func rereadWebClipIconDigest(webclipID: String) async throws -> String {
        try await authorizer.withAuthorizedRoot(for: .webClips) { root in
            let url = root
                .appendingPathComponent("\(webclipID).webclip", isDirectory: true)
                .appendingPathComponent("icon.png")
            guard let data = try AppearanceFileIO.readOptional(at: url), !data.isEmpty else {
                throw AppearanceError.ioFailed("WebClip icon.png not found.")
            }
            return AppearanceFileIO.sha256Hex(data)
        }
    }

    public func rereadCarPlaySlotDigest(fileName: String) async throws -> String {
        try beforeCarPlayReread?(fileName)
        return try await authorizer.withAuthorizedRoot(for: .carPlayWallpaperCache) { root in
            let url = root.appendingPathComponent(fileName)
            guard let data = try AppearanceFileIO.readOptional(at: url), !data.isEmpty else {
                throw AppearanceError.carPlayCacheNotFound
            }
            guard CPBitmapTemplate.hasCPBitmapSignature(data) else {
                throw AppearanceError.unrecognizedCPBitmap(data.count)
            }
            return AppearanceFileIO.sha256Hex(data)
        }
    }

    public func installedWallpaperExists(relative: String) async throws -> Bool {
        try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root in
            let url = try CustomizationFiles.checked(relative, in: root, missing: true)
            return FileManager().fileExists(atPath: url.path)
        }
    }
}
