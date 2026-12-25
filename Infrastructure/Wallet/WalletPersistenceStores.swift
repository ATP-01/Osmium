// SPDX-License-Identifier: GPL-3.0-only
//
// WalletPersistenceStores.swift
// Persistent stores for per-card Wallet backup manifests, multi-file transaction journals,
// and runtime applied/cache-regeneration state. Designed to coexist cleanly with
// JSONBlobStore, JSONVersionStore, and JSONJournalStore under StoragePaths.

import Foundation

// MARK: - Wallet Backup Manifest Store

public actor JSONWalletBackupStore: WalletBackupStoreProtocol {
    private let paths: StoragePaths
    private let walletVersionsRoot: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        self.walletVersionsRoot = paths.versionsDirectory.appendingPathComponent("wallet", isDirectory: true)
    }

    public func saveManifest(_ manifest: WalletBackupManifest) async throws {
        try paths.ensureDirectoriesExist()
        let url = manifestURL(cardID: manifest.cardID, versionID: manifest.versionID)
        let data = try AtomicFileIO.makeEncoder().encode(manifest)
        try AtomicFileIO.writeAtomically(data, to: url)
    }

    public func manifest(cardID: String, versionID: UUID) async throws -> WalletBackupManifest? {
        let url = manifestURL(cardID: cardID, versionID: versionID)
        let fm = FileManager()
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url, options: .uncached)
        let decoded = try AtomicFileIO.makeDecoder().decode(WalletBackupManifest.self, from: data)
        guard decoded.cardID == cardID, decoded.versionID == versionID else {
            throw WalletError.backupManifestInvalid(
                reason: "Manifest identity mismatch on disk for card \(cardID) version \(versionID.uuidString)."
            )
        }
        return decoded
    }

    public func manifests(forCardID cardID: String) async throws -> [WalletBackupManifest] {
        let cardDir = cardDirectoryURL(cardID: cardID)
        let fm = FileManager()
        guard fm.fileExists(atPath: cardDir.path) else {
            return []
        }
        let versionDirs = try fm.contentsOfDirectory(
            at: cardDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )
        let decoder = AtomicFileIO.makeDecoder()
        var out: [WalletBackupManifest] = []
        for dir in versionDirs {
            let fileURL = dir.appendingPathComponent("manifest.json", isDirectory: false)
            guard fm.fileExists(atPath: fileURL.path) else { continue }
            let data = try Data(contentsOf: fileURL, options: .uncached)
            let manifest = try decoder.decode(WalletBackupManifest.self, from: data)
            if manifest.cardID == cardID {
                out.append(manifest)
            }
        }
        return out.sorted { $0.createdAt > $1.createdAt }
    }

    public func originalManifest(forCardID cardID: String) async throws -> WalletBackupManifest? {
        let all = try await manifests(forCardID: cardID)
        return all.first(where: { $0.pinnedOriginal })
    }

    public func pruneRollingBackups(
        forCardID cardID: String,
        keepRolling: Int,
        protectedVersionIDs: Set<UUID>
    ) async throws {
        guard keepRolling >= 0 else { return }
        let all = try await manifests(forCardID: cardID)
        let fm = FileManager()

        // Rolling retention applies separately to unpinned pre-write/pre-restore backups
        // and unpinned commit snapshots; pinned original and any version referenced by an
        // incomplete or blocked transaction are never deleted.
        let prunableBackups = all.filter { manifest in
            !manifest.pinnedOriginal &&
            !protectedVersionIDs.contains(manifest.versionID) &&
            (manifest.direction == .preWriteBackup || manifest.direction == .preRestoreBackup)
        }
        if prunableBackups.count > keepRolling {
            for obsolete in prunableBackups.dropFirst(keepRolling) {
                let dir = versionDirectoryURL(cardID: cardID, versionID: obsolete.versionID)
                try? fm.removeItem(at: dir)
            }
        }

        let prunableCommits = all.filter { manifest in
            !manifest.pinnedOriginal &&
            !protectedVersionIDs.contains(manifest.versionID) &&
            (manifest.direction == .postWriteCommit || manifest.direction == .restoreCommit)
        }
        if prunableCommits.count > keepRolling {
            for obsolete in prunableCommits.dropFirst(keepRolling) {
                let dir = versionDirectoryURL(cardID: cardID, versionID: obsolete.versionID)
                try? fm.removeItem(at: dir)
            }
        }
    }

    private func cardDirectoryURL(cardID: String) -> URL {
        walletVersionsRoot.appendingPathComponent(
            paths.sanitizedAssetDirectoryName(for: "wallet-card:\(cardID)"),
            isDirectory: true
        )
    }

    private func versionDirectoryURL(cardID: String, versionID: UUID) -> URL {
        cardDirectoryURL(cardID: cardID).appendingPathComponent(versionID.uuidString, isDirectory: true)
    }

    private func manifestURL(cardID: String, versionID: UUID) -> URL {
        versionDirectoryURL(cardID: cardID, versionID: versionID)
            .appendingPathComponent("manifest.json", isDirectory: false)
    }
}

// MARK: - Wallet Multi-File Journal Store

public actor JSONWalletJournalStore: WalletJournalStoreProtocol {
    private let paths: StoragePaths
    private let walletJournalDirectory: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        // Stored under `journal/wallet/` so `JSONJournalStore` (which scans `journal/*.json`)
        // never attempts to decode multi-file Wallet journals as single-file journals.
        self.walletJournalDirectory = paths.journalDirectory.appendingPathComponent("wallet", isDirectory: true)
    }

    public func save(_ journal: WalletTransactionJournal) async throws {
        try paths.ensureDirectoriesExist()
        let fm = FileManager()
        try fm.createDirectory(at: walletJournalDirectory, withIntermediateDirectories: true)
        let data = try AtomicFileIO.makeEncoder().encode(journal)
        try AtomicFileIO.writeAtomically(data, to: journalFileURL(for: journal.id))
    }

    public func journal(id: UUID) async throws -> WalletTransactionJournal? {
        let url = journalFileURL(for: id)
        let fm = FileManager()
        guard fm.fileExists(atPath: url.path) else {
            return nil
        }
        let data = try Data(contentsOf: url, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode(WalletTransactionJournal.self, from: data)
    }

    public func allJournals() async throws -> [WalletTransactionJournal] {
        let fm = FileManager()
        guard fm.fileExists(atPath: walletJournalDirectory.path) else {
            return []
        }
        let urls = try fm.contentsOfDirectory(
            at: walletJournalDirectory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        let decoder = AtomicFileIO.makeDecoder()
        var journals: [WalletTransactionJournal] = []
        for url in urls where url.pathExtension == "json" {
            let data = try Data(contentsOf: url, options: .uncached)
            let decoded = try decoder.decode(WalletTransactionJournal.self, from: data)
            journals.append(decoded)
        }
        return journals.sorted { $0.createdAt > $1.createdAt }
    }

    public func incompleteJournals() async throws -> [WalletTransactionJournal] {
        try await allJournals()
            .filter { $0.phase.isIncomplete }
            .sorted { $0.createdAt < $1.createdAt }
    }

    public func blockedJournals() async throws -> [WalletTransactionJournal] {
        try await allJournals()
            .filter { $0.needsManualResolution }
            .sorted { $0.updatedAt > $1.updatedAt }
    }

    public func blockedJournal(forCardID cardID: String) async throws -> WalletTransactionJournal? {
        try await blockedJournals().first { $0.cardIdentity.cardID == cardID }
    }

    public func protectedBackupVersionIDs(forCardID cardID: String) async throws -> Set<UUID> {
        let journals = try await allJournals().filter {
            $0.cardIdentity.cardID == cardID && ($0.phase.isIncomplete || $0.needsManualResolution)
        }
        var ids: Set<UUID> = []
        for journal in journals {
            ids.insert(journal.backupVersionID)
            if let restored = journal.restoredFromVersionID {
                ids.insert(restored)
            }
        }
        return ids
    }

    private func journalFileURL(for id: UUID) -> URL {
        walletJournalDirectory.appendingPathComponent("\(id.uuidString).json", isDirectory: false)
    }
}

// MARK: - Wallet Card Runtime State Store

public actor JSONWalletCardStateStore: WalletCardStateStoreProtocol {
    private let paths: StoragePaths
    private let stateURL: URL

    public init(paths: StoragePaths) {
        self.paths = paths
        self.stateURL = paths.stateDirectory.appendingPathComponent("wallet-card-states.json", isDirectory: false)
    }

    public func state(deviceID: String, cardID: String) async throws -> WalletCardRuntimeState? {
        let all = try loadMap()
        return all[compoundKey(deviceID: deviceID, cardID: cardID)]
    }

    public func save(_ state: WalletCardRuntimeState) async throws {
        try paths.ensureDirectoriesExist()
        var all = try loadMap()
        all[compoundKey(deviceID: state.deviceID, cardID: state.cardID)] = state
        let data = try AtomicFileIO.makeEncoder().encode(all)
        try AtomicFileIO.writeAtomically(data, to: stateURL)
    }

    public func allStates(deviceID: String) async throws -> [String: WalletCardRuntimeState] {
        let all = try loadMap()
        var filtered: [String: WalletCardRuntimeState] = [:]
        for value in all.values where value.deviceID == deviceID {
            filtered[value.cardID] = value
        }
        return filtered
    }

    private func compoundKey(deviceID: String, cardID: String) -> String {
        "\(deviceID)::\(cardID)"
    }

    private func loadMap() throws -> [String: WalletCardRuntimeState] {
        let fm = FileManager()
        guard fm.fileExists(atPath: stateURL.path) else {
            return [:]
        }
        let data = try Data(contentsOf: stateURL, options: .uncached)
        return try AtomicFileIO.makeDecoder().decode([String: WalletCardRuntimeState].self, from: data)
    }
}
