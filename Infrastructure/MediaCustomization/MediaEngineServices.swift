// SPDX-License-Identifier: GPL-3.0-only
import Foundation

/// Composition root for the media customization engines.
///
/// Every engine keeps its own transaction behaviour; this type only wires
/// authorized roots through `MediaAccessRegistry` and owns the Osmium-local
/// storage directories used for journals, backups, and captured sounds.
public struct MediaEngineServices: Sendable {
    public let registry: MediaAccessRegistry
    public let deviceID: String
    public let storageDirectory: URL
    public let captureStore: CaptureStore
    public let soundRepository: SoundRepository
    public let launchArtworkEngine: LaunchArtworkEngine
    public let passcodeKeypadEngine: PasscodeKeypadEngine
    public let dialerKeypadEngine: DialerKeypadEngine

    public init(
        paths: StoragePaths,
        journalStore: any JournalStoreProtocol,
        blobStore: (any BlobStoreProtocol)? = nil,
        rootProvider: (any MediaRootProviding)? = nil,
        captureProvider: (any NotificationCaptureProviding)? = nil,
        deviceID: String? = nil
    ) {
        let storage = paths.rootDirectory.appendingPathComponent("Media", isDirectory: true)
        try? FileManager().createDirectory(at: storage, withIntermediateDirectories: true)

        let resolvedDeviceID = deviceID ?? MediaDeviceIdentity.resolve(in: paths.stateDirectory)
        let registry = MediaAccessRegistry(root: rootProvider, capture: captureProvider)

        self.registry = registry
        self.deviceID = resolvedDeviceID
        self.storageDirectory = storage

        self.captureStore = CaptureStore(
            storageDirectory: storage.appendingPathComponent("CapturedSounds", isDirectory: true),
            deviceID: resolvedDeviceID
        )

        self.soundRepository = SoundRepository(
            storageDirectory: storage,
            deviceID: resolvedDeviceID,
            journalStore: journalStore,
            blobStore: blobStore,
            containerResolver: { app in
                try registry.requireRoot().appContainerRoot(for: app)
            },
            groupResolver: { app, group in
                try registry.requireRoot().appGroupRoot(for: app, group: group)
            },
            groupInventory: { app in
                (try? registry.requireRoot().appGroupIdentifiers(for: app)) ?? []
            }
        )

        self.launchArtworkEngine = LaunchArtworkEngine(
            storageDirectory: storage,
            deviceID: resolvedDeviceID,
            journalStore: journalStore,
            blobStore: blobStore,
            containerResolver: { app in
                try registry.requireRoot().appContainerRoot(for: app)
            }
        )

        self.passcodeKeypadEngine = PasscodeKeypadEngine(
            io: MediaRootKeypadThemeIO(resolve: {
                try registry.requireRoot().passcodeLibraryRoot()
            }),
            backupDirectory: storage.appendingPathComponent("PasscodeBackups", isDirectory: true),
            journalStore: journalStore,
            blobStore: blobStore
        )

        self.dialerKeypadEngine = DialerKeypadEngine(
            backupDirectory: storage.appendingPathComponent("DialerBackups", isDirectory: true),
            journalStore: journalStore,
            blobStore: blobStore
        )
    }
}
