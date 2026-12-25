// SPDX-License-Identifier: GPL-3.0-only
// Derived in part from WQ Files (WQTheme.m, WQThemeNaming.h).
import Foundation

public actor LocalThemeRepository: ThemeRepositoryProtocol {
    private struct RepositoryState: Codable, Sendable {
        var activeThemeID: String
        var digestsByID: [String: ThemeResourceDigest]

        init(
            activeThemeID: String = ThemeSelection.defaultID,
            digestsByID: [String: ThemeResourceDigest] = [:]
        ) {
            self.activeThemeID = activeThemeID
            self.digestsByID = digestsByID
        }
    }

    private struct BackupMetadata: Codable, Sendable {
        let snapshotID: UUID
        let targetIdentifier: String
        let previousActiveThemeID: String
        let hadPreviousImportedFile: Bool
        let previousDigest: ThemeResourceDigest?
        let createdAt: Date
    }

    private let rootDirectory: URL
    private let importedDirectory: URL
    private let builtInDirectory: URL
    private let backupsDirectory: URL
    private let stateURL: URL

    public init(rootDirectory: URL, builtInDirectory: URL? = nil) {
        let standardizedRoot = rootDirectory.standardizedFileURL
        self.rootDirectory = standardizedRoot
        self.importedDirectory = standardizedRoot.appendingPathComponent("imported", isDirectory: true)
        self.builtInDirectory = (builtInDirectory ?? standardizedRoot.appendingPathComponent("builtin", isDirectory: true))
            .standardizedFileURL
        self.backupsDirectory = standardizedRoot.appendingPathComponent("backups", isDirectory: true)
        self.stateURL = standardizedRoot.appendingPathComponent("theme-state.json")
    }

    /// Seeds a read-only built-in theme package into the built-in directory.
    public func registerBuiltInTheme(identifier: String? = nil, data: Data) async throws -> ThemePackage {
        try ensureDirectories()
        let parsed = try ThemePackageParser.parse(data, identifierOverride: identifier, builtIn: true)
        let destination = builtInFileURL(for: parsed.identifier)
        try AtomicFileIO.writeAtomically(data, to: destination)

        let reread = try Data(contentsOf: destination, options: .uncached)
        _ = try ThemePackageParser.verifyDigest(of: reread, against: parsed.digest)
        return parsed
    }

    /// Registers the bundled built-in themes. Idempotent: the same bytes
    /// are rewritten, so user-imported overrides (which shadow built-ins
    /// by identifier) are never touched.
    public func seedBuiltInThemes() async throws {
        for builtIn in Self.builtInThemes {
            let data = try ThemePackageParser.encode(builtIn)
            let destination = builtInFileURL(for: builtIn.identifier)
            if let existing = try? Data(contentsOf: destination, options: .uncached),
               existing == data {
                continue
            }
            _ = try await registerBuiltInTheme(identifier: builtIn.identifier, data: data)
        }
    }

    private static var builtInThemes: [ThemePackage] {
        [graphiteTheme, amberTheme]
    }

    private static func makeBuiltIn(
        identifier: String,
        name: String,
        darkAccent: String,
        lightAccent: String,
        darkBase: String,
        lightBase: String
    ) -> ThemePackage {
        func color(_ hex: String) -> ThemeColor { ThemeColor(hexString: hex)! }
        return ThemePackage(
            identifier: identifier,
            name: name,
            author: "Osmium",
            builtIn: true,
            cardStyle: .standard,
            dark: ThemeAppearance(
                baseTop: color(darkBase), baseBottom: color(darkBase),
                glows: [color(darkAccent)], accent: color(darkAccent)
            ),
            light: ThemeAppearance(
                baseTop: color(lightBase), baseBottom: color(lightBase),
                glows: [color(lightAccent)], accent: color(lightAccent)
            ),
            tiles: [:],
            digest: ThemeResourceDigest(
                rawPayloadSHA256: "", canonicalJSONSHA256: "", byteCount: 0, sectionDigests: [:]
            )
        )
    }

    private static var graphiteTheme: ThemePackage {
        makeBuiltIn(
            identifier: "osmium-graphite", name: "Osmium Graphite",
            darkAccent: "#2DD4BF", lightAccent: "#0F766E",
            darkBase: "#0B1220", lightBase: "#F2F7F7"
        )
    }

    private static var amberTheme: ThemePackage {
        makeBuiltIn(
            identifier: "osmium-amber", name: "Osmium Amber",
            darkAccent: "#FBBF24", lightAccent: "#B45309",
            darkBase: "#171106", lightBase: "#FBF6EC"
        )
    }

    public nonisolated func parseAndValidate(data: Data) throws -> ThemePackage {
        try ThemePackageParser.parse(data)
    }

    public func listThemes() async throws -> [ThemePackage] {
        try ensureDirectories()
        var byID: [String: ThemePackage] = [:]

        for (directory, isBuiltIn) in [(builtInDirectory, true), (importedDirectory, false)] {
            let fm = FileManager()
            guard fm.fileExists(atPath: directory.path) else { continue }
            let files = try fm.contentsOfDirectory(atPath: directory.path)
            for fileName in files where (fileName as NSString).pathExtension == "wqtheme" {
                let fileURL = directory.appendingPathComponent(fileName)
                guard let data = try? Data(contentsOf: fileURL, options: .uncached) else { continue }
                let identifier = (fileName as NSString).deletingPathExtension
                if let theme = try? ThemePackageParser.parse(
                    data,
                    identifierOverride: identifier,
                    builtIn: isBuiltIn
                ) {
                    byID[identifier] = theme
                }
            }
        }

        return byID.values.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }

    public func activeThemeID() async throws -> String {
        try loadState().activeThemeID
    }

    public func activeTheme() async throws -> ThemePackage? {
        let identifier = try loadState().activeThemeID
        if ThemeSelection.reservedIdentifiers.contains(identifier) {
            return nil
        }
        guard let resolved = resolveThemeFile(identifier: identifier) else {
            return nil
        }
        guard let data = try? Data(contentsOf: resolved.url, options: .uncached) else {
            return nil
        }
        return try? ThemePackageParser.parse(
            data,
            identifierOverride: identifier,
            builtIn: resolved.builtIn
        )
    }

    public func setActiveTheme(id: String) async throws {
        try ensureDirectories()
        if !ThemeSelection.reservedIdentifiers.contains(id) {
            guard resolveThemeFile(identifier: id) != nil else {
                throw ThemePackageError.themeNotFound(id)
            }
        }
        var state = try loadState()
        state.activeThemeID = id
        try saveState(state)
    }

    public func installTheme(data: Data, activate: Bool = true) async throws -> ThemeInstallReceipt {
        try ensureDirectories()

        // Parse & validate before mutating any state or files
        let parsed = try ThemePackageParser.parse(data)

        let installed = try await listThemes()
        var installedNamesByID: [String: String] = [:]
        for item in installed {
            installedNamesByID[item.identifier] = item.name
        }

        let targetIdentifier = ThemeNaming.installIdentifier(
            name: parsed.name,
            baseIdentifier: parsed.identifier,
            installedNamesByID: installedNamesByID
        )

        var state = try loadState()
        let previousActiveID = state.activeThemeID
        let destinationURL = importedFileURL(for: targetIdentifier)
        let fm = FileManager()
        let hadExistingImported = fm.fileExists(atPath: destinationURL.path)

        let snapshotID = UUID()
        var previousDigest: ThemeResourceDigest?
        if hadExistingImported {
            let previousBytes = try Data(contentsOf: destinationURL, options: .uncached)
            let previousParsed = try? ThemePackageParser.parse(
                previousBytes,
                identifierOverride: targetIdentifier,
                builtIn: false
            )
            previousDigest = previousParsed?.digest ?? state.digestsByID[targetIdentifier]
            try AtomicFileIO.writeAtomically(previousBytes, to: backupPayloadURL(for: snapshotID))
        }

        let metadata = BackupMetadata(
            snapshotID: snapshotID,
            targetIdentifier: targetIdentifier,
            previousActiveThemeID: previousActiveID,
            hadPreviousImportedFile: hadExistingImported,
            previousDigest: previousDigest,
            createdAt: Date()
        )
        try saveBackupMetadata(metadata)

        do {
            try AtomicFileIO.writeAtomically(data, to: destinationURL)
            let reread = try Data(contentsOf: destinationURL, options: .uncached)
            let verified = try ThemePackageParser.verifyDigest(of: reread, against: parsed.digest)

            let finalTheme = ThemePackage(
                identifier: targetIdentifier,
                name: verified.name,
                author: verified.author,
                builtIn: false,
                cardStyle: verified.cardStyle,
                dark: verified.dark,
                light: verified.light,
                hasExplicitDark: verified.hasExplicitDark,
                hasExplicitLight: verified.hasExplicitLight,
                tiles: verified.tiles,
                digest: verified.digest
            )

            state.digestsByID[targetIdentifier] = finalTheme.digest
            if activate {
                state.activeThemeID = targetIdentifier
            }
            try saveState(state)

            return ThemeInstallReceipt(
                theme: finalTheme,
                replacedPreviousIdentifier: hadExistingImported ? targetIdentifier : nil,
                previousActiveThemeID: previousActiveID,
                backupSnapshotID: snapshotID,
                installedFilePath: destinationURL.path
            )
        } catch {
            // Roll back destination file on any write/verification failure
            if hadExistingImported, let restoredBytes = try? Data(contentsOf: backupPayloadURL(for: snapshotID)) {
                try? AtomicFileIO.writeAtomically(restoredBytes, to: destinationURL)
            } else {
                try? fm.removeItem(at: destinationURL)
            }
            throw error
        }
    }

    public func installTheme(from url: URL, activate: Bool = true) async throws -> ThemeInstallReceipt {
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let data: Data
        do {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            data = try handle.read(upToCount: ThemePackageParser.maxByteLimit + 1) ?? Data()
        } catch {
            throw ThemePackageError.ioFailed("Could not read theme file: \(error.localizedDescription)")
        }

        return try await installTheme(data: data, activate: activate)
    }

    public func exportTheme(id: String, overrideName: String? = nil) async throws -> Data {
        guard let resolved = resolveThemeFile(identifier: id) else {
            throw ThemePackageError.themeNotFound(id)
        }
        let data: Data
        do {
            data = try Data(contentsOf: resolved.url, options: .uncached)
        } catch {
            throw ThemePackageError.ioFailed(error.localizedDescription)
        }
        let theme = try ThemePackageParser.parse(data, identifierOverride: id, builtIn: resolved.builtIn)
        return try exportThemePackage(theme, overrideName: overrideName)
    }

    public nonisolated func exportThemePackage(_ theme: ThemePackage, overrideName: String? = nil) throws -> Data {
        let encoded = try ThemePackageParser.encode(theme, overrideName: overrideName)
        // Self-verify round-trip before returning exported bytes
        _ = try ThemePackageParser.parse(encoded)
        return encoded
    }

    public func deleteTheme(id: String) async throws -> ThemeRestoreReceipt {
        try ensureDirectories()
        let fm = FileManager()
        let importedURL = importedFileURL(for: id)
        let builtInURL = builtInFileURL(for: id)

        guard fm.fileExists(atPath: importedURL.path) else {
            if fm.fileExists(atPath: builtInURL.path) {
                throw ThemePackageError.builtInThemeProtected(id)
            }
            throw ThemePackageError.themeNotFound(id)
        }

        do {
            try fm.removeItem(at: importedURL)
        } catch {
            throw ThemePackageError.ioFailed(error.localizedDescription)
        }

        var state = try loadState()
        let fellBackToBuiltIn = fm.fileExists(atPath: builtInURL.path)
        var restoredTheme: ThemePackage?

        if fellBackToBuiltIn {
            let builtInBytes = try Data(contentsOf: builtInURL, options: .uncached)
            let builtInTheme = try ThemePackageParser.parse(
                builtInBytes,
                identifierOverride: id,
                builtIn: true
            )
            state.digestsByID[id] = builtInTheme.digest
            restoredTheme = builtInTheme
        } else {
            state.digestsByID.removeValue(forKey: id)
            if state.activeThemeID == id {
                state.activeThemeID = ThemeSelection.defaultID
            }
        }

        try saveState(state)
        return ThemeRestoreReceipt(
            activeThemeID: state.activeThemeID,
            restoredTheme: restoredTheme,
            removedImportedIdentifier: id,
            fellBackToBuiltIn: fellBackToBuiltIn
        )
    }

    public func restorePreviousInstallation(receipt: ThemeInstallReceipt) async throws -> ThemeRestoreReceipt {
        try ensureDirectories()
        let fm = FileManager()
        var state = try loadState()

        let targetID = receipt.theme.identifier
        let importedURL = importedFileURL(for: targetID)
        var restoredTheme: ThemePackage?
        var removedImportedID: String?
        var fellBackToBuiltIn = false

        if let snapshotID = receipt.backupSnapshotID,
           let metadata = try loadBackupMetadata(snapshotID: snapshotID) {
            if metadata.hadPreviousImportedFile {
                let payloadURL = backupPayloadURL(for: snapshotID)
                guard fm.fileExists(atPath: payloadURL.path) else {
                    throw ThemePackageError.ioFailed("Missing backup payload for snapshot \(snapshotID.uuidString).")
                }
                let previousBytes = try Data(contentsOf: payloadURL, options: .uncached)
                if let expectedDigest = metadata.previousDigest {
                    _ = try ThemePackageParser.verifyDigest(of: previousBytes, against: expectedDigest)
                }
                try AtomicFileIO.writeAtomically(previousBytes, to: importedURL)
                let reread = try Data(contentsOf: importedURL, options: .uncached)
                let reparsed = try ThemePackageParser.parse(
                    reread,
                    identifierOverride: targetID,
                    builtIn: false
                )
                state.digestsByID[targetID] = reparsed.digest
                restoredTheme = reparsed
            } else {
                if fm.fileExists(atPath: importedURL.path) {
                    try fm.removeItem(at: importedURL)
                    removedImportedID = targetID
                }
                let builtInURL = builtInFileURL(for: targetID)
                if fm.fileExists(atPath: builtInURL.path) {
                    let builtInBytes = try Data(contentsOf: builtInURL, options: .uncached)
                    let builtInTheme = try ThemePackageParser.parse(
                        builtInBytes,
                        identifierOverride: targetID,
                        builtIn: true
                    )
                    state.digestsByID[targetID] = builtInTheme.digest
                    restoredTheme = builtInTheme
                    fellBackToBuiltIn = true
                } else {
                    state.digestsByID.removeValue(forKey: targetID)
                }
            }
        } else if fm.fileExists(atPath: importedURL.path) {
            try fm.removeItem(at: importedURL)
            removedImportedID = targetID
            state.digestsByID.removeValue(forKey: targetID)
        }

        let desiredActive = receipt.previousActiveThemeID
        if ThemeSelection.reservedIdentifiers.contains(desiredActive)
            || resolveThemeFile(identifier: desiredActive) != nil {
            state.activeThemeID = desiredActive
        } else {
            state.activeThemeID = ThemeSelection.defaultID
        }
        try saveState(state)

        return ThemeRestoreReceipt(
            activeThemeID: state.activeThemeID,
            restoredTheme: restoredTheme,
            removedImportedIdentifier: removedImportedID,
            fellBackToBuiltIn: fellBackToBuiltIn
        )
    }

    public func restoreDefaultTheme() async throws -> ThemeRestoreReceipt {
        try ensureDirectories()
        var state = try loadState()
        state.activeThemeID = ThemeSelection.defaultID
        try saveState(state)
        return ThemeRestoreReceipt(
            activeThemeID: ThemeSelection.defaultID,
            restoredTheme: nil,
            removedImportedIdentifier: nil,
            fellBackToBuiltIn: false
        )
    }

    public func verifyInstalledTheme(id: String) async throws -> ThemeResourceDigest {
        guard let resolved = resolveThemeFile(identifier: id) else {
            throw ThemePackageError.themeNotFound(id)
        }
        let data: Data
        do {
            data = try Data(contentsOf: resolved.url, options: .uncached)
        } catch {
            throw ThemePackageError.ioFailed(error.localizedDescription)
        }

        let state = try loadState()
        if let recorded = state.digestsByID[id] {
            let verified = try ThemePackageParser.verifyDigest(of: data, against: recorded)
            return verified.digest
        }
        let parsed = try ThemePackageParser.parse(data, identifierOverride: id, builtIn: resolved.builtIn)
        return parsed.digest
    }

    // MARK: - Private Storage Helpers

    private func ensureDirectories() throws {
        let fm = FileManager()
        for dir in [rootDirectory, importedDirectory, builtInDirectory, backupsDirectory] {
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            } catch {
                throw ThemePackageError.ioFailed(error.localizedDescription)
            }
        }
    }

    private func importedFileURL(for identifier: String) -> URL {
        importedDirectory.appendingPathComponent("\(identifier).wqtheme")
    }

    private func builtInFileURL(for identifier: String) -> URL {
        builtInDirectory.appendingPathComponent("\(identifier).wqtheme")
    }

    private func backupMetadataURL(for snapshotID: UUID) -> URL {
        backupsDirectory.appendingPathComponent("\(snapshotID.uuidString).json")
    }

    private func backupPayloadURL(for snapshotID: UUID) -> URL {
        backupsDirectory.appendingPathComponent("\(snapshotID.uuidString).wqtheme")
    }

    private func resolveThemeFile(identifier: String) -> (url: URL, builtIn: Bool)? {
        let fm = FileManager()
        let imported = importedFileURL(for: identifier)
        if fm.fileExists(atPath: imported.path) {
            return (imported, false)
        }
        let builtIn = builtInFileURL(for: identifier)
        if fm.fileExists(atPath: builtIn.path) {
            return (builtIn, true)
        }
        return nil
    }

    private func loadState() throws -> RepositoryState {
        let fm = FileManager()
        guard fm.fileExists(atPath: stateURL.path) else {
            return RepositoryState()
        }
        do {
            let data = try Data(contentsOf: stateURL, options: .uncached)
            return try AtomicFileIO.makeDecoder().decode(RepositoryState.self, from: data)
        } catch {
            throw ThemePackageError.ioFailed("Failed to decode theme repository state: \(error.localizedDescription)")
        }
    }

    private func saveState(_ state: RepositoryState) throws {
        do {
            let data = try AtomicFileIO.makeEncoder().encode(state)
            try AtomicFileIO.writeAtomically(data, to: stateURL)
        } catch {
            throw ThemePackageError.ioFailed("Failed to save theme repository state: \(error.localizedDescription)")
        }
    }

    private func saveBackupMetadata(_ metadata: BackupMetadata) throws {
        do {
            let data = try AtomicFileIO.makeEncoder().encode(metadata)
            try AtomicFileIO.writeAtomically(data, to: backupMetadataURL(for: metadata.snapshotID))
        } catch {
            throw ThemePackageError.ioFailed("Failed to save theme backup metadata: \(error.localizedDescription)")
        }
    }

    private func loadBackupMetadata(snapshotID: UUID) throws -> BackupMetadata? {
        let url = backupMetadataURL(for: snapshotID)
        let fm = FileManager()
        guard fm.fileExists(atPath: url.path) else { return nil }
        do {
            let data = try Data(contentsOf: url, options: .uncached)
            return try AtomicFileIO.makeDecoder().decode(BackupMetadata.self, from: data)
        } catch {
            throw ThemePackageError.ioFailed("Failed to load theme backup metadata: \(error.localizedDescription)")
        }
    }
}
