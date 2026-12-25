// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltX/CustomizationThemes.swift & GestaltX/CustomizationStore.swift).
// Wallpaper descriptor conventions: Gester (MIT), Erosion (GPL-3.0).
// Integrated with caller-authorized system location access and Osmium Blob/Version/Journal stores.
import Foundation
import ImageIO
import UniformTypeIdentifiers

public enum WallpaperPackages {
    /// Display name for an imported pack file. Picked files are copied into
    /// the imports folder as `<UUID>-<original name>` for collision safety;
    /// that storage prefix must not leak into the pack's user-visible name.
    public static func displayName(fromFileName fileName: String) -> String {
        let base = (fileName as NSString).deletingPathExtension
        // "<36-char UUID>-<rest>"
        if base.count > 37 {
            let prefix = String(base.prefix(36))
            let separatorIndex = base.index(base.startIndex, offsetBy: 36)
            if base[separatorIndex] == "-", UUID(uuidString: prefix) != nil {
                let stripped = String(base[base.index(after: separatorIndex)...])
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !stripped.isEmpty { return stripped }
            }
        }
        return base
    }

    private static let containers = Set([
        "descriptor",
        "descriptors",
        "ordered-descriptor",
        "ordered-descriptors",
        "video-descriptor",
        "video-descriptors"
    ])

    public static func descriptors(in root: URL) throws -> [(URL, WallpaperProvider)] {
        let fm = FileManager()
        guard let iterator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        var result: [(URL, WallpaperProvider)] = []
        for case let folder as URL in iterator {
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            if folder.lastPathComponent == "__MACOSX" {
                iterator.skipDescendants()
                continue
            }
            let names = try fm.contentsOfDirectory(atPath: folder.path)
            let identifiesDescriptor = names.contains("com.apple.posterkit.provider.descriptor.identifier")
            let childOfContainer = containers.contains(folder.deletingLastPathComponent().lastPathComponent.lowercased()) &&
                names.contains(where: { name in
                    (try? folder.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true
                })
            guard identifiesDescriptor || childOfContainer else { continue }
            let lower = folder.path.lowercased()
            let provider: WallpaperProvider = lower.contains("mercury") ? .mercury :
                (lower.contains("video-descriptor") || lower.contains("photosposter") || names.contains("VideoCAML")) ? .video : .collections
            result.append((folder, provider))
            iterator.skipDescendants()
        }
        guard !result.isEmpty, result.count <= 30 else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }
        return result
    }

    public static func randomize(_ folder: URL) throws {
        let fm = FileManager()
        let number = Int.random(in: 100_000...Int(Int32.max))
        let marker = folder.appendingPathComponent("com.apple.posterkit.provider.descriptor.identifier")
        if !fm.fileExists(atPath: marker.path) {
            try Data(String(number).utf8).write(to: marker, options: .atomic)
        }
        guard let iterator = fm.enumerator(at: folder, includingPropertiesForKeys: [.isRegularFileKey]) else { return }
        for case let url as URL in iterator {
            guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            switch url.lastPathComponent {
            case "com.apple.posterkit.provider.descriptor.identifier":
                try Data(String(number).utf8).write(to: url, options: .atomic)
            case "com.apple.posterkit.provider.contents.userInfo", "Wallpaper.plist":
                let data = try CustomizationFiles.read(url)
                guard var plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                    throw AppearanceError.noCompatibleWallpaperDescriptors
                }
                plist[url.lastPathComponent == "Wallpaper.plist" ? "identifier" : "wallpaperRepresentingIdentifier"] = number
                let encoded = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
                try encoded.write(to: url, options: .atomic)
            default:
                break
            }
        }
    }

    public static func providerPaths(in root: URL, provider: WallpaperProvider) throws -> [String] {
        let base = "Library/Application Support/PRBPosterExtensionDataStore"
        let store: URL
        do {
            store = try CustomizationFiles.checked(base, in: root)
        } catch {
            throw AppearanceError.posterBoardStoreNotFound
        }
        let fm = FileManager()
        let versions = try fm.contentsOfDirectory(atPath: store.path).compactMap(Int.init).sorted(by: >)
        for version in versions {
            let paths = provider.identifiers.map { "\(base)/\(version)/Extensions/\($0)/descriptors" }
            let existing = paths.filter { relative in
                guard let url = try? CustomizationFiles.checked(relative, in: root) else { return false }
                return (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            }
            if let first = existing.first {
                // Single active provider only (Samae): writing the
                // same descriptor into two provider stores can trap
                // PosterBoard's wallpaper picker. Without a verified
                // ProviderInfo determination, the first existing provider is
                // the safe choice — wrong pick means the wallpaper
                // does not appear, double write risks the picker.
                return [first]
            }
        }
        throw AppearanceError.posterBoardStoreNotFound
    }
}

public enum CustomizationImages {
    public static func png(_ data: Data, size: Int = 512) throws -> Data {
        guard data.count <= 24 * 1024 * 1024,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: max(32, min(size, 1024))
              ] as CFDictionary) else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil) else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AppearanceError.noCompatibleWallpaperDescriptors
        }
        return output as Data
    }

    public static func thumbnail(in root: URL) throws -> Data? {
        let fm = FileManager()
        guard let iterator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        for case let url as URL in iterator {
            guard ["png", "jpg", "jpeg", "heic"].contains(url.pathExtension.lowercased()),
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  (values.fileSize ?? Int.max) < 12 * 1024 * 1024 else {
                continue
            }
            if let result = try? png(CustomizationFiles.read(url), size: 640) {
                return result
            }
        }
        return nil
    }
}

public actor WallpaperPackageEngine: WallpaperPackageEngineProtocol {
    private static let posterBoardDefaultsRelativePath = "Library/Preferences/com.apple.PosterBoard.unprotectedUserDefaults.plist"

    private let authorizer: any AppearanceLocationAuthorizer
    private let storageDirectory: URL
    private let recorder: AppearanceJournalRecorder

    private var deviceID: String { recorder.persistence.deviceID }
    private var wallpapersDirectory: URL { storageDirectory.appendingPathComponent("Wallpapers", isDirectory: true) }
    private var posterBoardDefaultsStorage: URL { storageDirectory.appendingPathComponent("PosterBoardDefaults", isDirectory: true) }

    public init(
        authorizer: any AppearanceLocationAuthorizer,
        storageDirectory: URL,
        persistence: AppearancePersistence
    ) {
        self.authorizer = authorizer
        self.storageDirectory = storageDirectory.standardizedFileURL
        self.recorder = AppearanceJournalRecorder(persistence: persistence)
    }

    private func folder(for id: UUID) -> URL {
        wallpapersDirectory.appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func manifestURL(for id: UUID) -> URL {
        folder(for: id).appendingPathComponent("Pack.plist")
    }

    private func loadPack(_ id: UUID) throws -> WallpaperPack {
        let url = manifestURL(for: id)
        guard FileManager().fileExists(atPath: url.path) else {
            throw AppearanceError.wallpaperPackNotFound(id)
        }
        return try decodePack(Data(contentsOf: url), id: id)
    }

    private func decodePack(_ data: Data, id: UUID) throws -> WallpaperPack {
        let pack = try PropertyListDecoder().decode(WallpaperPack.self, from: data)
        guard pack.id == id else {
            throw AppearanceError.unsafePath("Pack manifest UUID mismatch for \(id.uuidString).")
        }
        return pack
    }

    private func savePack(_ pack: WallpaperPack) throws {
        try CustomizationFiles.saveVerified(pack, to: manifestURL(for: pack.id))
    }

    private func installationRecordsURL(_ id: UUID) throws -> URL {
        try CustomizationFiles.checked("WallpaperInstallations/\(id.uuidString).plist", in: storageDirectory, missing: true)
    }

    private func installationRecords(_ id: UUID) throws -> [Data] {
        let url = try installationRecordsURL(id)
        guard FileManager().fileExists(atPath: url.path) else { return [] }
        let records = try PropertyListDecoder().decode([Data].self, from: CustomizationFiles.read(url))
        for record in records {
            _ = try decodePack(record, id: id)
        }
        return records
    }

    // MARK: - List & Import (Never mutates device container)

    public func listWallpapers() async throws -> [WallpaperPack] {
        let fm = FileManager()
        try fm.createDirectory(at: wallpapersDirectory, withIntermediateDirectories: true)
        return try fm.contentsOfDirectory(at: wallpapersDirectory, includingPropertiesForKeys: nil).compactMap { url in
            guard let id = UUID(uuidString: url.lastPathComponent) else { return nil }
            return try loadPack(id)
        }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func importWallpaperArchive(at sourceURL: URL, id: UUID = UUID()) async throws -> [WallpaperPack] {
        let fm = FileManager()
        if fm.fileExists(atPath: manifestURL(for: id).path) {
            _ = try loadPack(id)
            return try await listWallpapers()
        }
        let temporary = fm.temporaryDirectory.appendingPathComponent("Osmium-Wallpaper-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: temporary) }
        try SafeZipArchive.extract(sourceURL, into: temporary)
        return try await importDescriptors(
            in: temporary,
            name: WallpaperPackages.displayName(fromFileName: sourceURL.lastPathComponent),
            id: id
        )
    }

    public func importGeneratedDescriptorDirectory(
        at directoryURL: URL,
        name: String,
        id: UUID = UUID()
    ) async throws -> [WallpaperPack] {
        let fm = FileManager()
        if fm.fileExists(atPath: manifestURL(for: id).path) {
            _ = try loadPack(id)
            return try await listWallpapers()
        }
        return try await importDescriptors(in: directoryURL, name: name, id: id)
    }

    private func importDescriptors(in temporary: URL, name: String, id: UUID) async throws -> [WallpaperPack] {
        let fm = FileManager()
        let descriptors = try WallpaperPackages.descriptors(in: temporary)
        let destination = folder(for: id)
        try fm.createDirectory(at: wallpapersDirectory, withIntermediateDirectories: true)
        let staging = wallpapersDirectory.appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        var saved = false
        defer {
            if !saved {
                try? fm.removeItem(at: staging)
            }
        }
        try fm.createDirectory(at: staging, withIntermediateDirectories: false)

        var pack = WallpaperPack(id: id, name: name, descriptors: [])
        for (sourceFolder, provider) in descriptors {
            let folderName = UUID().uuidString
            let target = staging.appendingPathComponent(folderName)
            try fm.copyItem(at: sourceFolder, to: target)
            if provider != .mercury {
                try WallpaperPackages.randomize(target)
            }
            let files = try CustomizationFiles.tree(target)
            guard !files.isEmpty else {
                throw AppearanceError.noCompatibleWallpaperDescriptors
            }
            pack.descriptors.append(WallpaperDescriptor(folder: folderName, provider: provider))
            if pack.preview == nil, let image = try CustomizationImages.thumbnail(in: target) {
                try image.write(to: staging.appendingPathComponent("Preview.png"), options: .atomic)
                pack.preview = "Preview.png"
            }
        }
        try CustomizationFiles.saveVerified(pack, to: staging.appendingPathComponent("Pack.plist"))
        try fm.moveItem(at: staging, to: destination)
        saved = true
        return try await listWallpapers()
    }

    public func wallpaperPreview(id: UUID) async throws -> Data? {
        guard let previewName = try loadPack(id).preview else { return nil }
        return try CustomizationFiles.read(CustomizationFiles.checked(previewName, in: folder(for: id)))
    }

    // MARK: - Delete Imported Copy (Keeps Applied Installation Ownership Records)

    public func deleteImportedWallpaper(id: UUID) async throws {
        try FileManager().createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let directory = try CustomizationFiles.checked("Wallpapers/\(id.uuidString)", in: storageDirectory, missing: true)
        let fm = FileManager()
        guard fm.fileExists(atPath: directory.path) else { return }
        let data = try CustomizationFiles.read(CustomizationFiles.checked("Pack.plist", in: directory))
        let pack = try decodePack(data, id: id)
        if !pack.installations.isEmpty || pack.installedDevice != nil {
            var records = try installationRecords(id)
            if !records.contains(data) {
                records.append(data)
                try CustomizationFiles.saveVerified(records, to: installationRecordsURL(id))
            }
        }
        try fm.removeItem(at: directory)
    }

    // MARK: - Apply Wallpaper (Real Container Copy + Verification + PosterBoard Refresh + Osmium Version/Journal)

    public func applyWallpaper(id: UUID) async throws -> WallpaperApplyReceipt {
        try await recorder.withLock(assetID: AppearanceAssetIDs.wallpaperPack(id: id)) {
            try await self.applyWallpaperLocked(id: id)
        }
    }

    private func applyWallpaperLocked(id: UUID) async throws -> WallpaperApplyReceipt {
        let initialPack = try loadPack(id)
        let assetID = AppearanceAssetIDs.wallpaperPack(id: id)
        if !initialPack.installations.isEmpty {
            // Repeat Apply is not a shortcut to a fabricated receipt: every
            // recorded installation must still exist in the PosterBoard
            // container with exactly the descriptor tree hashes captured at
            // install time (and matching a descriptor in the local pack),
            // and PosterBoard is really refreshed again. Any drift throws
            // instead of reporting the pack as applied.
            let packFolder = folder(for: id)
            // Immutable: captured by the @Sendable authorized-root closure below.
            let descriptorTrees: [[String: String]] = try initialPack.descriptors.map { descriptor in
                guard UUID(uuidString: descriptor.folder) != nil else {
                    throw AppearanceError.unsafePath(descriptor.folder)
                }
                let source = try CustomizationFiles.checked(descriptor.folder, in: packFolder)
                return try CustomizationFiles.tree(source)
            }
            let installations = initialPack.installations
            let defaultsStorage = posterBoardDefaultsStorage
            let currentDevice = deviceID
            try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root in
                for entry in installations {
                    guard entry.committed, descriptorTrees.contains(entry.files) else {
                        throw AppearanceError.externalModificationDetected(entry.relative)
                    }
                    let url = try Self.installationURL(entry.relative, root: root)
                    guard FileManager().fileExists(atPath: url.path),
                          try CustomizationFiles.tree(url) == entry.files else {
                        throw AppearanceError.externalModificationDetected(entry.relative)
                    }
                }
                _ = try Self.refreshPosterBoard(
                    root: root,
                    defaultsStorage: defaultsStorage,
                    device: currentDevice
                )
            }
            let latestVersion = try await recorder.persistence.versionStore.latestVersion(for: assetID)
            return WallpaperApplyReceipt(
                pack: initialPack,
                installedRelatives: initialPack.installations.map(\.relative),
                posterBoardRefreshed: true,
                transactionID: UUID(),
                committedVersionID: latestVersion?.id ?? UUID()
            )
        }

        let packFolder = folder(for: id)
        let packManifest = manifestURL(for: id)
        let defaultsStorage = posterBoardDefaultsStorage
        let currentDevice = deviceID
        let taskID = UUID()

        // Capture pre-apply PosterBoard defaults state for Osmium backup version + journal.
        let beforeDefaults = try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root -> Data? in
            let url = try CustomizationFiles.checked(Self.posterBoardDefaultsRelativePath, in: root, missing: true)
            return try AppearanceFileIO.readOptional(at: url)
        }
        let beforeDefaultsBlob = try await recorder.storeOptionalBlob(beforeDefaults)
        let backupVersion = try await recorder.recordVersion(
            assetID: assetID,
            primaryRelativePath: Self.posterBoardDefaultsRelativePath,
            direction: .preWriteBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: Self.posterBoardDefaultsRelativePath,
                    existed: beforeDefaults != nil,
                    blobDigest: beforeDefaultsBlob.digest,
                    bytes: beforeDefaultsBlob.bytes
                )
            ],
            note: "Backup before applying wallpaper pack '\(initialPack.name)'",
            pinIfFirst: true
        )

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: assetID,
            relativePath: Self.posterBoardDefaultsRelativePath,
            beforeExisted: beforeDefaults != nil,
            beforeDigest: beforeDefaultsBlob.digest,
            beforeBytes: beforeDefaultsBlob.bytes,
            afterExisted: true,
            afterDigest: nil,
            afterBytes: 0,
            backupVersionID: backupVersion.id
        )

        do {
            try await recorder.transition(&journal, to: .writing)

            let (appliedPack, afterDefaultsData) = try await authorizer.withAuthorizedRoot(
                for: .posterBoardContainer
            ) { root -> (WallpaperPack, Data) in
                let fm = FileManager()
                var workingPack = initialPack
                workingPack.installedDevice = currentDevice

                do {
                    for descriptor in workingPack.descriptors {
                        guard UUID(uuidString: descriptor.folder) != nil else {
                            throw AppearanceError.unsafePath(descriptor.folder)
                        }
                        let source = try CustomizationFiles.checked(descriptor.folder, in: packFolder)
                        let hashes = try CustomizationFiles.tree(source)
                        for providerPath in try WallpaperPackages.providerPaths(in: root, provider: descriptor.provider) {
                            let relative = providerPath + "/" + UUID().uuidString
                            let target = try Self.installationURL(relative, root: root)
                            let stage = try Self.stageURL(relative, root: root)
                            guard !fm.fileExists(atPath: target.path), !fm.fileExists(atPath: stage.path) else {
                                throw AppearanceError.externalModificationDetected(relative)
                            }
                            // Persist ownership BEFORE touching the target container.
                            workingPack.installations.append(WallpaperInstallation(relative: relative, files: hashes))
                            try CustomizationFiles.saveVerified(workingPack, to: packManifest)

                            try fm.copyItem(at: source, to: stage)
                            guard try CustomizationFiles.tree(stage) == hashes else {
                                throw AppearanceError.externalModificationDetected(relative)
                            }
                            try fm.moveItem(at: stage, to: target)
                            guard try CustomizationFiles.tree(target) == hashes else {
                                throw AppearanceError.externalModificationDetected(relative)
                            }
                            workingPack.installations[workingPack.installations.count - 1].committed = true
                            try CustomizationFiles.saveVerified(workingPack, to: packManifest)
                        }
                    }

                    let updatedDefaults = try Self.refreshPosterBoard(
                        root: root,
                        defaultsStorage: defaultsStorage,
                        device: currentDevice
                    )
                    return (workingPack, updatedDefaults)
                } catch {
                    let originalError = error
                    var remaining: [WallpaperInstallation] = []
                    for entry in workingPack.installations {
                        do {
                            try Self.removeInstallation(entry, root: root)
                        } catch {
                            remaining.append(entry)
                        }
                    }
                    workingPack.installations = remaining
                    if remaining.isEmpty {
                        workingPack.installedDevice = nil
                    }
                    do {
                        try CustomizationFiles.saveVerified(workingPack, to: packManifest)
                    } catch {
                        throw AppearanceError.externalModificationDetected(
                            "Wallpaper rollback manifest could not be saved (\(error.localizedDescription)); ownership records may be stale. Original error: \(originalError.localizedDescription)")
                    }
                    if !remaining.isEmpty {
                        throw AppearanceError.externalModificationDetected(
                            "Some wallpaper descriptors could not be rolled back; ownership records have been kept."
                        )
                    }
                    throw originalError
                }
            }

            try await recorder.transition(&journal, to: .verifying)
            let afterDefaultsBlob = try await recorder.persistence.blobStore.store(data: afterDefaultsData)
            var commitEntries = [
                VersionEntry(
                    relativePath: Self.posterBoardDefaultsRelativePath,
                    existed: true,
                    blobDigest: afterDefaultsBlob.digest,
                    bytes: afterDefaultsBlob.bytes
                )
            ]
            for installation in appliedPack.installations {
                for (fileRel, digest) in installation.files.sorted(by: { $0.key < $1.key }) {
                    commitEntries.append(
                        VersionEntry(
                            relativePath: "\(installation.relative)/\(fileRel)",
                            existed: true,
                            blobDigest: digest,
                            bytes: 0
                        )
                    )
                }
            }

            let committedVersion = try await recorder.recordVersion(
                assetID: assetID,
                primaryRelativePath: Self.posterBoardDefaultsRelativePath,
                direction: .postWriteCommit,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: commitEntries,
                note: "Applied wallpaper pack '\(appliedPack.name)' (\(appliedPack.installations.count) descriptor(s))"
            )
            try await recorder.transition(&journal, to: .completed)

            return WallpaperApplyReceipt(
                pack: appliedPack,
                installedRelatives: appliedPack.installations.map(\.relative),
                posterBoardRefreshed: true,
                transactionID: journal.id,
                committedVersionID: committedVersion.id
            )
        } catch {
            try? await recorder.transition(&journal, to: .failed, errorMessage: error.localizedDescription)
            throw error
        }
    }

    // MARK: - Remove & Restore Original (Never Touches Unowned Neighbor Descriptors or Unrelated Prefs)

    public func removeWallpaper(id: UUID) async throws -> [WallpaperPack] {
        try await recorder.withLock(assetID: AppearanceAssetIDs.wallpaperPack(id: id)) {
            try await self.removeWallpaperLocked(id: id)
        }
    }

    private func removeWallpaperLocked(id: UUID) async throws -> [WallpaperPack] {
        let fm = FileManager()
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let directory = try CustomizationFiles.checked("Wallpapers/\(id.uuidString)", in: storageDirectory, missing: true)
        let hasImport = fm.fileExists(atPath: directory.path)
        let imported = hasImport ? try loadPack(id) : nil
        var packs = try installationRecords(id).map { try decodePack($0, id: id) }
        if let imported { packs.append(imported) }
        guard !packs.isEmpty else {
            throw AppearanceError.wallpaperPackNotFound(id)
        }

        let currentDevice = deviceID
        var installations: [WallpaperInstallation] = []
        for pack in packs where !pack.installations.isEmpty {
            guard pack.installedDevice == currentDevice else {
                throw AppearanceError.deviceMismatch(
                    expected: currentDevice,
                    actual: pack.installedDevice ?? "unknown"
                )
            }
            for entry in pack.installations {
                if let index = installations.firstIndex(where: { $0.relative == entry.relative }) {
                    guard installations[index].files == entry.files else {
                        throw AppearanceError.externalModificationDetected(entry.relative)
                    }
                    installations[index].committed = installations[index].committed || entry.committed
                } else {
                    installations.append(entry)
                }
            }
        }

        if !installations.isEmpty {
            let immutableInstallations = installations
            let defaultsStorage = posterBoardDefaultsStorage
            try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root in
                let fm = FileManager()
                // Validate EVERY installed descriptor tree hash before deleting the first one.
                for entry in immutableInstallations {
                    let url = try Self.installationURL(entry.relative, root: root)
                    if fm.fileExists(atPath: url.path),
                       entry.committed,
                       try CustomizationFiles.tree(url) != entry.files {
                        throw AppearanceError.externalModificationDetected(entry.relative)
                    }
                }
                for entry in immutableInstallations {
                    try Self.removeInstallation(entry, root: root)
                }
                // Verify absence, then refresh PosterBoard so it drops
                // the removed descriptors instead of serving them stale.
                for entry in immutableInstallations {
                    for url in [
                        try Self.installationURL(entry.relative, root: root),
                        try Self.stageURL(entry.relative, root: root)
                    ] where fm.fileExists(atPath: url.path) {
                        throw AppearanceError.ioFailed(
                            "Wallpaper descriptor still present after uninstall: \(entry.relative)"
                        )
                    }
                }
                _ = try Self.refreshPosterBoard(
                    root: root,
                    defaultsStorage: defaultsStorage,
                    device: currentDevice
                )
            }
        }

        if var pack = imported {
            pack.installations = []
            pack.installedDevice = nil
            try savePack(pack)
        }
        let recordsURL = try installationRecordsURL(id)
        if fm.fileExists(atPath: recordsURL.path) {
            try fm.removeItem(at: recordsURL)
        }
        // Uninstall removes only the installed descriptors from the device
        // container. The local imported package stays in the library so it
        // can be re-applied; deleting it is the separate delete-local action.
        return try await listWallpapers()
    }

    public func hasRestorableWallpapers() async throws -> Bool {
        let currentDevice = deviceID
        if try await listWallpapers().contains(where: { $0.isApplied && ($0.installedDevice == nil || $0.installedDevice == currentDevice) }) {
            return true
        }
        if try !deletedPackInstallationIDs().owned.isEmpty {
            return true
        }
        return posterBoardDefaultsJournalHasOriginals()
    }

    public func restoreOriginalWallpapers() async throws -> [WallpaperPack] {
        let packs = try await listWallpapers()
        let currentDevice = deviceID
        let owned = packs.filter { $0.isApplied && ($0.installedDevice == nil || $0.installedDevice == currentDevice) }
        let leftover = try deletedPackInstallationIDs()
        let foreign = leftover.foreign || packs.contains { $0.isApplied && $0.installedDevice != nil && $0.installedDevice != currentDevice }

        guard !owned.isEmpty || !leftover.owned.isEmpty || posterBoardDefaultsJournalHasOriginals() else {
            if foreign {
                throw AppearanceError.deviceMismatch(expected: currentDevice, actual: "other-device")
            }
            throw AppearanceError.nothingToRestore
        }

        let taskID = UUID()
        let defaultsAssetID = AppearanceAssetIDs.posterBoardDefaults(deviceID: currentDevice)
        let beforeDefaults = try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root -> Data? in
            let url = try CustomizationFiles.checked(Self.posterBoardDefaultsRelativePath, in: root, missing: true)
            return try AppearanceFileIO.readOptional(at: url)
        }
        let beforeBlob = try await recorder.storeOptionalBlob(beforeDefaults)
        let backupVersion = try await recorder.recordVersion(
            assetID: defaultsAssetID,
            primaryRelativePath: Self.posterBoardDefaultsRelativePath,
            direction: .preRestoreBackup,
            taskID: taskID,
            entries: [
                VersionEntry(
                    relativePath: Self.posterBoardDefaultsRelativePath,
                    existed: beforeDefaults != nil,
                    blobDigest: beforeBlob.digest,
                    bytes: beforeBlob.bytes
                )
            ],
            note: "Pre-restoreOriginalWallpapers backup"
        )

        var journal = try await recorder.createPreparedJournal(
            taskID: taskID,
            assetID: defaultsAssetID,
            relativePath: Self.posterBoardDefaultsRelativePath,
            beforeExisted: beforeDefaults != nil,
            beforeDigest: beforeBlob.digest,
            beforeBytes: beforeBlob.bytes,
            afterExisted: true,
            afterDigest: nil,
            afterBytes: 0,
            backupVersionID: backupVersion.id
        )

        do {
            try await recorder.transition(&journal, to: .writing)

            // Validate EVERY pack (owned and deleted-pack leftovers)
            // before deleting any of them, so one externally modified
            // descriptor cannot leave a half-restored state.
            var leftoverInstallations: [WallpaperInstallation] = []
            for id in leftover.owned {
                for pack in try installationRecords(id).map({ try decodePack($0, id: id) }) {
                    leftoverInstallations.append(contentsOf: pack.installations)
                }
            }
            let allInstallations = owned.flatMap(\.installations) + leftoverInstallations
            if !allInstallations.isEmpty {
                try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root in
                    let fm = FileManager()
                    for entry in allInstallations {
                        let url = try Self.installationURL(entry.relative, root: root)
                        if fm.fileExists(atPath: url.path),
                           entry.committed,
                           try CustomizationFiles.tree(url) != entry.files {
                            throw AppearanceError.externalModificationDetected(entry.relative)
                        }
                    }
                }
            }

            // Uninstall deleted packs first.
            for id in leftover.owned {
                _ = try await removeWallpaper(id: id)
            }

            let defaultsStorage = posterBoardDefaultsStorage
            let restoredDefaults = try await authorizer.withAuthorizedRoot(for: .posterBoardContainer) { root -> Data? in
                let fm = FileManager()
                for pack in owned {
                    for entry in pack.installations {
                        let url = try Self.installationURL(entry.relative, root: root)
                        if fm.fileExists(atPath: url.path),
                           entry.committed,
                           try CustomizationFiles.tree(url) != entry.files {
                            throw AppearanceError.externalModificationDetected(entry.relative)
                        }
                    }
                }
                for pack in owned {
                    for entry in pack.installations {
                        try Self.removeInstallation(entry, root: root)
                    }
                }
                let writer = CustomizationFileTransaction(
                    root: root,
                    storage: defaultsStorage,
                    device: currentDevice
                )
                if writer.hasOriginals {
                    try writer.restore()
                }
                // Verify the owned descriptors are gone, then refresh
                // PosterBoard. Refresh runs before Originals.plist is
                // deleted so it cannot recreate a restorable journal
                // entry for the just-restored defaults.
                for pack in owned {
                    for entry in pack.installations {
                        for url in [
                            try Self.installationURL(entry.relative, root: root),
                            try Self.stageURL(entry.relative, root: root)
                        ] where fm.fileExists(atPath: url.path) {
                            throw AppearanceError.ioFailed(
                                "Wallpaper descriptor still present after restore: \(entry.relative)"
                            )
                        }
                    }
                }
                _ = try Self.refreshPosterBoard(
                    root: root,
                    defaultsStorage: defaultsStorage,
                    device: currentDevice
                )
                let originalsURL = defaultsStorage.appendingPathComponent("Originals.plist")
                if fm.fileExists(atPath: originalsURL.path) {
                    try fm.removeItem(at: originalsURL)
                }
                let defaultsURL = try CustomizationFiles.checked(Self.posterBoardDefaultsRelativePath, in: root, missing: true)
                return try AppearanceFileIO.readOptional(at: defaultsURL)
            }

            for pack in owned {
                var updated = pack
                updated.installations = []
                updated.installedDevice = nil
                try savePack(updated)
            }

            try await recorder.transition(&journal, to: .verifying)
            let restoredBlob = try await recorder.storeOptionalBlob(restoredDefaults)
            _ = try await recorder.recordVersion(
                assetID: defaultsAssetID,
                primaryRelativePath: Self.posterBoardDefaultsRelativePath,
                direction: .restoreCommit,
                taskID: taskID,
                parentVersionID: backupVersion.id,
                entries: [
                    VersionEntry(
                        relativePath: Self.posterBoardDefaultsRelativePath,
                        existed: restoredDefaults != nil,
                        blobDigest: restoredBlob.digest,
                        bytes: restoredBlob.bytes
                    )
                ],
                note: "Restored original PosterBoard defaults and removed Osmium-installed descriptors"
            )
            try await recorder.transition(&journal, to: .completed)

            return try await listWallpapers()
        } catch {
            try? await recorder.transition(&journal, to: .failed, errorMessage: error.localizedDescription)
            throw error
        }
    }

    // MARK: - Static Container Helpers

    private static func stageURL(_ relative: String, root: URL) throws -> URL {
        let target = try installationURL(relative, root: root)
        return target.deletingLastPathComponent().appendingPathComponent(".Osmium-stage-\(target.lastPathComponent)")
    }

    private static func installationURL(_ relative: String, root: URL) throws -> URL {
        let pieces = relative.split(separator: "/").map(String.init)
        guard pieces.count == 8,
              Array(pieces[0...2]) == ["Library", "Application Support", "PRBPosterExtensionDataStore"],
              Int(pieces[3]) != nil,
              pieces[4] == "Extensions",
              pieces[6] == "descriptors",
              WallpaperProvider.collections.identifiers.contains(pieces[5]) ||
                WallpaperProvider.mercury.identifiers.contains(pieces[5]) ||
                WallpaperProvider.video.identifiers.contains(pieces[5]),
              UUID(uuidString: pieces[7]) != nil else {
            throw AppearanceError.unsafePath(relative)
        }
        return try CustomizationFiles.checked(relative, in: root, missing: true)
    }

    private static func removeInstallation(_ entry: WallpaperInstallation, root: URL) throws {
        let fm = FileManager()
        for url in [try installationURL(entry.relative, root: root), try stageURL(entry.relative, root: root)] {
            guard fm.fileExists(atPath: url.path) else { continue }
            let actual = try CustomizationFiles.tree(url)
            guard actual.allSatisfy({ entry.files[$0.key] == $0.value }),
                  !entry.committed || actual == entry.files else {
                throw AppearanceError.externalModificationDetected(entry.relative)
            }
            try fm.removeItem(at: url)
        }
    }

    private static func refreshPosterBoard(root: URL, defaultsStorage: URL, device: String) throws -> Data {
        let path = Self.posterBoardDefaultsRelativePath
        let url = try CustomizationFiles.checked(path, in: root, missing: true)
        let fm = FileManager()
        var values: [String: Any] = [:]
        var before = CustomizationOriginal(data: nil)
        if fm.fileExists(atPath: url.path) {
            let data = try CustomizationFiles.read(url)
            guard let dictionary = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
                throw AppearanceError.corruptFile(url.lastPathComponent)
            }
            values = dictionary
            before = CustomizationOriginal(data: data)
        }
        // Gester's refresh flag merged into existing PosterBoard defaults without replacing unrelated keys.
        values["PBF_RESET_FILE_PROTECTIONS"] = true
        let encoded = try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0)
        let writer = CustomizationFileTransaction(root: root, storage: defaultsStorage, device: device)
        try writer.replace([path: encoded], expected: [path: before])
        return encoded
    }

    private func deletedPackInstallationIDs() throws -> (owned: [UUID], foreign: Bool) {
        let fm = FileManager()
        try fm.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
        let directory = try CustomizationFiles.checked("WallpaperInstallations", in: storageDirectory, missing: true)
        guard fm.fileExists(atPath: directory.path) else { return ([], false) }
        let values = try directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
        guard values.isDirectory == true, values.isSymbolicLink != true else {
            throw AppearanceError.unsafePath(directory.path)
        }
        var owned: [UUID] = []
        var foreign = false
        for url in try fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]
        ) {
            guard url.pathExtension.lowercased() == "plist",
                  let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent) else { continue }
            let packFolder = try CustomizationFiles.checked("Wallpapers/\(id.uuidString)", in: storageDirectory, missing: true)
            if fm.fileExists(atPath: packFolder.path) { continue }
            let snapshots = try installationRecords(id).map { try decodePack($0, id: id) }
            if snapshots.contains(where: { !$0.installations.isEmpty && $0.installedDevice == deviceID }) {
                owned.append(id)
            } else if snapshots.contains(where: { !$0.installations.isEmpty && $0.installedDevice != nil && $0.installedDevice != deviceID }) {
                foreign = true
            }
        }
        return (owned.sorted { $0.uuidString < $1.uuidString }, foreign)
    }

    private func posterBoardDefaultsJournalHasOriginals() -> Bool {
        let url = posterBoardDefaultsStorage.appendingPathComponent("Originals.plist")
        guard FileManager().fileExists(atPath: url.path),
              let journal = try? PropertyListDecoder().decode(CustomizationJournal.self, from: Data(contentsOf: url)),
              journal.device == deviceID else {
            return false
        }
        return !journal.originals.isEmpty
    }
}
