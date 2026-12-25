import Foundation

public final class DocumentFileService: FileManagerServiceProtocol, Sendable {
    public static let maxEditableTextBytes: Int64 = 4_000_000
    private static let tempFilePrefix = ".osmium-tmp-"

    public let rootURL: URL
    private let blobStore: (any BlobStoreProtocol)?
    private let versionStore: (any VersionStoreProtocol)?
    private let storagePaths: StoragePaths?

    public init(
        rootURL: URL,
        blobStore: (any BlobStoreProtocol)? = nil,
        versionStore: (any VersionStoreProtocol)? = nil,
        storagePaths: StoragePaths? = nil
    ) {
        let fm = FileManager()
        try? fm.createDirectory(at: rootURL, withIntermediateDirectories: true)
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        self.blobStore = blobStore
        self.versionStore = versionStore
        self.storagePaths = storagePaths
    }

    public static func defaultDocumentsDirectory() -> URL {
        let fm = FileManager()
        if let docs = fm.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? fm.createDirectory(at: docs, withIntermediateDirectories: true)
            return docs
        }
        let fallback = fm.temporaryDirectory.appendingPathComponent("OsmiumDocuments", isDirectory: true)
        try? fm.createDirectory(at: fallback, withIntermediateDirectories: true)
        return fallback
    }

    // MARK: - Path & Name Validation

    public func validateItemName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0"),
              trimmed != ".",
              trimmed != "..",
              !trimmed.hasPrefix(".")
        else {
            throw OsmiumError.invalidFileName(name)
        }
        return trimmed
    }

    public func resolveURL(forRelativePath relativePath: String) throws -> URL {
        let normalized = normalizeRelativePath(relativePath)
        if normalized.isEmpty {
            return rootURL
        }

        let segments = normalized.split(separator: "/", omittingEmptySubsequences: false)
        var current = rootURL
        for segmentSub in segments {
            let segment = String(segmentSub)
            guard !segment.isEmpty,
                  segment != ".",
                  segment != "..",
                  !segment.contains("\\"),
                  !segment.contains("\0")
            else {
                throw OsmiumError.pathOutsideWorkspace(relativePath)
            }
            current = current.appendingPathComponent(segment, isDirectory: false)
        }

        let candidate = current.standardizedFileURL
        let rootPath = rootURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard candidate.path == rootPath || candidate.path.hasPrefix(rootPrefix) else {
            throw OsmiumError.pathOutsideWorkspace(relativePath)
        }
        return candidate
    }

    private func normalizeRelativePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty { return "" }
        return trimmed
    }

    private func joinRelativePath(parent: String, childName: String) -> String {
        let normalizedParent = normalizeRelativePath(parent)
        return normalizedParent.isEmpty ? childName : "\(normalizedParent)/\(childName)"
    }

    private func relativePath(for url: URL) -> String? {
        let standardized = url.standardizedFileURL.resolvingSymlinksInPath()
        let rootPath = rootURL.path
        let rootPrefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if standardized.path == rootPath {
            return ""
        }
        guard standardized.path.hasPrefix(rootPrefix) else {
            return nil
        }
        return String(standardized.path.dropFirst(rootPrefix.count))
    }

    // MARK: - Listing & Search

    public func listDirectory(
        relativePath: String,
        sort: FileSortOption = .name,
        ascending: Bool = true,
        foldersFirst: Bool = true
    ) async throws -> [FileItem] {
        let dirURL = try resolveURL(forRelativePath: relativePath)
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
            throw OsmiumError.fileNotFound(relativePath)
        }
        guard isDir.boolValue else {
            throw OsmiumError.notADirectory(relativePath)
        }

        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ]
        let urls = try fm.contentsOfDirectory(
            at: dirURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles]
        )

        var items: [FileItem] = []
        items.reserveCapacity(urls.count)
        for url in urls {
            let name = url.lastPathComponent
            if name.hasPrefix(Self.tempFilePrefix) { continue }
            let itemRel = joinRelativePath(parent: relativePath, childName: name)
            if let item = makeFileItem(url: url, relativePath: itemRel, fm: fm) {
                items.append(item)
            }
        }
        return sortItems(items, by: sort, ascending: ascending, foldersFirst: foldersFirst)
    }

    public func search(
        query: String,
        inDirectory relativePath: String,
        scope: FileSearchScope,
        sort: FileSortOption = .name,
        ascending: Bool = true,
        foldersFirst: Bool = true
    ) async throws -> [FileItem] {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty else {
            return try await listDirectory(
                relativePath: relativePath,
                sort: sort,
                ascending: ascending,
                foldersFirst: foldersFirst
            )
        }

        if scope == .currentFolder {
            let current = try await listDirectory(
                relativePath: relativePath,
                sort: sort,
                ascending: ascending,
                foldersFirst: foldersFirst
            )
            return current.filter { $0.name.localizedCaseInsensitiveContains(trimmedQuery) }
        }

        let dirURL = try resolveURL(forRelativePath: relativePath)
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: dirURL.path, isDirectory: &isDir) else {
            throw OsmiumError.fileNotFound(relativePath)
        }
        guard isDir.boolValue else {
            throw OsmiumError.notADirectory(relativePath)
        }

        let keys: [URLResourceKey] = [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ]
        guard let enumerator = fm.enumerator(
            at: dirURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var matches: [FileItem] = []
        // nextObject() instead of for-in: DirectoryEnumerator.makeIterator() is unavailable in async contexts.
        while let element = enumerator.nextObject() {
            guard let url = element as? URL else { continue }
            let name = url.lastPathComponent
            if name.hasPrefix(Self.tempFilePrefix) { continue }
            guard name.localizedCaseInsensitiveContains(trimmedQuery) else { continue }
            if let rel = self.relativePath(for: url),
               let item = makeFileItem(url: url, relativePath: rel, fm: fm) {
                matches.append(item)
            }
        }
        return sortItems(matches, by: sort, ascending: ascending, foldersFirst: foldersFirst)
    }

    // MARK: - Create / Read / Atomic Save / Restore

    public func createDirectory(name: String, inDirectory parentRelativePath: String) async throws -> FileItem {
        let validName = try validateItemName(name)
        let parentURL = try resolveURL(forRelativePath: parentRelativePath)
        let fm = FileManager()

        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parentURL.path, isDirectory: &parentIsDir) else {
            throw OsmiumError.fileNotFound(parentRelativePath)
        }
        guard parentIsDir.boolValue else {
            throw OsmiumError.notADirectory(parentRelativePath)
        }

        let childRelativePath = joinRelativePath(parent: parentRelativePath, childName: validName)
        let targetURL = try resolveURL(forRelativePath: childRelativePath)
        guard !fm.fileExists(atPath: targetURL.path) else {
            throw OsmiumError.fileAlreadyExists(validName)
        }

        do {
            try fm.createDirectory(at: targetURL, withIntermediateDirectories: false)
        } catch {
            throw OsmiumError.ioFailed(error.localizedDescription)
        }

        guard let item = makeFileItem(url: targetURL, relativePath: childRelativePath, fm: fm) else {
            throw OsmiumError.fileNotFound(childRelativePath)
        }
        return item
    }

    public func createTextFile(
        name: String,
        content: String,
        inDirectory parentRelativePath: String
    ) async throws -> FileSaveResult {
        let validName = try validateItemName(name)
        let parentURL = try resolveURL(forRelativePath: parentRelativePath)
        let fm = FileManager()

        var parentIsDir: ObjCBool = false
        guard fm.fileExists(atPath: parentURL.path, isDirectory: &parentIsDir) else {
            throw OsmiumError.fileNotFound(parentRelativePath)
        }
        guard parentIsDir.boolValue else {
            throw OsmiumError.notADirectory(parentRelativePath)
        }

        let childRelativePath = joinRelativePath(parent: parentRelativePath, childName: validName)
        let targetURL = try resolveURL(forRelativePath: childRelativePath)
        guard !fm.fileExists(atPath: targetURL.path) else {
            throw OsmiumError.fileAlreadyExists(validName)
        }

        return try await saveTextFile(
            relativePath: childRelativePath,
            content: content,
            expectedBaseHash: nil
        )
    }

    public func readTextFile(relativePath: String) async throws -> LoadedTextFile {
        let normalized = normalizeRelativePath(relativePath)
        let targetURL = try resolveURL(forRelativePath: normalized)
        let fm = FileManager()

        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
            throw OsmiumError.fileNotFound(normalized)
        }
        guard !isDir.boolValue else {
            throw OsmiumError.ioFailed("Cannot open folder as text file.")
        }

        let values = try targetURL.resourceValues(forKeys: [.fileSizeKey])
        let size = Int64(values.fileSize ?? 0)
        if size > Self.maxEditableTextBytes {
            throw OsmiumError.fileTooLargeForTextEditing(bytes: size, limit: Self.maxEditableTextBytes)
        }

        let data: Data
        do {
            data = try Data(contentsOf: targetURL, options: .uncached)
        } catch {
            throw OsmiumError.ioFailed(error.localizedDescription)
        }

        guard let text = String(data: data, encoding: .utf8) else {
            throw OsmiumError.encodingFailed
        }

        guard let item = makeFileItem(url: targetURL, relativePath: normalized, fm: fm) else {
            throw OsmiumError.fileNotFound(normalized)
        }

        let snapshot = FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(data),
            bytes: Int64(data.count)
        )

        let asset = Asset.documentFile(relativePath: normalized)
        let versions = (try? await versionStore?.versions(for: asset.id)) ?? []

        return LoadedTextFile(
            item: item,
            text: text,
            snapshot: snapshot,
            versions: versions
        )
    }

    public func saveTextFile(
        relativePath: String,
        content: String,
        expectedBaseHash: String?
    ) async throws -> FileSaveResult {
        let normalized = normalizeRelativePath(relativePath)
        let targetURL = try resolveURL(forRelativePath: normalized)
        let data = Data(content.utf8)
        let targetBytes = Int64(data.count)
        if targetBytes > Self.maxEditableTextBytes {
            throw OsmiumError.fileTooLargeForTextEditing(bytes: targetBytes, limit: Self.maxEditableTextBytes)
        }

        let parentDir = targetURL.deletingLastPathComponent()
        do {
            let fm = FileManager()
            var parentIsDir: ObjCBool = false
            guard fm.fileExists(atPath: parentDir.path, isDirectory: &parentIsDir), parentIsDir.boolValue else {
                throw OsmiumError.fileNotFound(parentDir.lastPathComponent)
            }
        }

        let beforeSnapshot = try await currentSnapshot(relativePath: normalized)
        if let expectedBaseHash {
            guard beforeSnapshot.existed, beforeSnapshot.sha256 == expectedBaseHash else {
                throw OsmiumError.baselineConflict(expectedHash: expectedBaseHash, actualHash: beforeSnapshot.sha256)
            }
        }

        let newHash = TextDiffEngine.sha256Hex(data)
        let asset = Asset.documentFile(relativePath: normalized)
        let taskID = UUID()

        // 1. Persist pre-write backup version if stores are configured
        var backupVersionID: UUID? = nil
        if let blobStore, let versionStore {
            let existingVersions = (try? await versionStore.versions(for: asset.id)) ?? []
            var backupDigest: String? = nil
            if beforeSnapshot.existed {
                let existingData = try Data(contentsOf: targetURL, options: .uncached)
                let backupBlob = try await blobStore.store(data: existingData)
                backupDigest = backupBlob.digest
            }
            let backupManifest = VersionManifest(
                versionID: UUID(),
                assetID: asset.id,
                parentVersionID: existingVersions.first?.id,
                direction: .preWriteBackup,
                taskID: taskID,
                note: nil,
                entries: [
                    VersionEntry(
                        relativePath: normalized,
                        existed: beforeSnapshot.existed,
                        blobDigest: backupDigest,
                        bytes: beforeSnapshot.bytes
                    )
                ]
            )
            let savedBackup = try await versionStore.save(
                manifest: backupManifest,
                relativePath: normalized,
                pinned: existingVersions.isEmpty
            )
            backupVersionID = savedBackup.id
        }

        // 2. Stage in the same directory (same volume) & verify staged bytes
        let stagedURL = parentDir.appendingPathComponent("\(Self.tempFilePrefix)\(UUID().uuidString)", isDirectory: false)
        do {
            try AtomicFileIO.writeAndSync(data, to: stagedURL)
            let stagedReread = try Data(contentsOf: stagedURL, options: .uncached)
            guard TextDiffEngine.sha256Hex(stagedReread) == newHash,
                  Int64(stagedReread.count) == targetBytes
            else {
                throw OsmiumError.stagingVerificationFailed
            }

            // 3. Atomic rename into destination
            try AtomicFileIO.atomicRename(from: stagedURL, to: targetURL)
        } catch {
            try? FileManager().removeItem(at: stagedURL)
            throw error
        }

        // 4. Independent reread SHA-256 verification
        let verifiedData: Data
        do {
            verifiedData = try Data(contentsOf: targetURL, options: .uncached)
        } catch {
            throw OsmiumError.ioFailed(error.localizedDescription)
        }
        let verifiedHash = TextDiffEngine.sha256Hex(verifiedData)
        guard verifiedHash == newHash, Int64(verifiedData.count) == targetBytes else {
            throw OsmiumError.verificationMismatch(expectedHash: newHash, actualHash: verifiedHash)
        }

        // 5. Commit version record if stores are configured
        var committedVersionID: UUID? = nil
        if let blobStore, let versionStore {
            let targetBlob = try await blobStore.store(data: verifiedData)
            let commitManifest = VersionManifest(
                versionID: UUID(),
                assetID: asset.id,
                parentVersionID: backupVersionID,
                direction: .postWriteCommit,
                taskID: taskID,
                note: nil,
                entries: [
                    VersionEntry(
                        relativePath: normalized,
                        existed: true,
                        blobDigest: targetBlob.digest,
                        bytes: targetBlob.bytes
                    )
                ]
            )
            let savedCommit = try await versionStore.save(
                manifest: commitManifest,
                relativePath: normalized,
                pinned: false
            )
            committedVersionID = savedCommit.id
        }

        guard let updatedItem = makeFileItem(url: targetURL, relativePath: normalized, fm: FileManager()) else {
            throw OsmiumError.fileNotFound(normalized)
        }

        return FileSaveResult(
            item: updatedItem,
            sha256: verifiedHash,
            bytes: targetBytes,
            backupVersionID: backupVersionID,
            committedVersionID: committedVersionID
        )
    }

    public func restoreVersion(
        versionID: UUID,
        relativePath: String,
        expectedBaseExisted: Bool,
        expectedBaseHash: String?
    ) async throws -> WriteReceipt {
        guard let blobStore, let versionStore else {
            throw OsmiumError.ioFailed("Version store is unavailable.")
        }
        guard let targetVersion = try await versionStore.version(id: versionID) else {
            throw OsmiumError.versionNotFound(versionID)
        }

        let normalized = normalizeRelativePath(relativePath)
        let targetURL = try resolveURL(forRelativePath: normalized)

        let current = try await currentSnapshot(relativePath: normalized)
        guard current.existed == expectedBaseExisted,
              current.sha256 == expectedBaseHash
        else {
            throw OsmiumError.baselineConflict(expectedHash: expectedBaseHash, actualHash: current.sha256)
        }

        let asset = Asset.documentFile(relativePath: normalized)
        let taskID = UUID()
        let existingVersions = try await versionStore.versions(for: asset.id)

        var currentDigest: String? = nil
        if current.existed {
            let currentData = try Data(contentsOf: targetURL, options: .uncached)
            let blob = try await blobStore.store(data: currentData)
            currentDigest = blob.digest
        }

        let preRestoreManifest = VersionManifest(
            versionID: UUID(),
            assetID: asset.id,
            parentVersionID: existingVersions.first?.id,
            direction: .preRestoreBackup,
            taskID: taskID,
            note: "Backup before restoring \(versionID.uuidString.prefix(8))",
            entries: [
                VersionEntry(
                    relativePath: normalized,
                    existed: current.existed,
                    blobDigest: currentDigest,
                    bytes: current.bytes
                )
            ]
        )
        let preRestoreRecord = try await versionStore.save(
            manifest: preRestoreManifest,
            relativePath: normalized,
            pinned: false
        )

        let verifiedExisted: Bool
        let verifiedHash: String?
        let verifiedBytes: Int64

        if targetVersion.existed {
            guard let digest = targetVersion.contentDigest else {
                throw OsmiumError.blobMissing(versionID.uuidString)
            }
            let restoreData = try await blobStore.read(digest: digest)
            let parentDir = targetURL.deletingLastPathComponent()
            try FileManager().createDirectory(at: parentDir, withIntermediateDirectories: true)
            let stagedURL = parentDir.appendingPathComponent("\(Self.tempFilePrefix)\(UUID().uuidString)", isDirectory: false)
            do {
                try AtomicFileIO.writeAndSync(restoreData, to: stagedURL)
                try AtomicFileIO.atomicRename(from: stagedURL, to: targetURL)
            } catch {
                try? FileManager().removeItem(at: stagedURL)
                throw error
            }
            let reread = try Data(contentsOf: targetURL, options: .uncached)
            let actualHash = TextDiffEngine.sha256Hex(reread)
            guard actualHash == digest else {
                throw OsmiumError.verificationMismatch(expectedHash: digest, actualHash: actualHash)
            }
            verifiedExisted = true
            verifiedHash = actualHash
            verifiedBytes = Int64(reread.count)
        } else {
            let localFM = FileManager()
            if localFM.fileExists(atPath: targetURL.path) {
                try localFM.removeItem(at: targetURL)
            }
            guard !localFM.fileExists(atPath: targetURL.path) else {
                throw OsmiumError.verificationExistenceMismatch(expectedExisted: false, actualExisted: true)
            }
            verifiedExisted = false
            verifiedHash = nil
            verifiedBytes = 0
        }

        let commitManifest = VersionManifest(
            versionID: UUID(),
            assetID: asset.id,
            parentVersionID: preRestoreRecord.id,
            direction: .restoreCommit,
            taskID: taskID,
            note: "Restored \(versionID.uuidString.prefix(8))",
            entries: [
                VersionEntry(
                    relativePath: normalized,
                    existed: verifiedExisted,
                    blobDigest: verifiedHash,
                    bytes: verifiedBytes
                )
            ]
        )
        let committed = try await versionStore.save(
            manifest: commitManifest,
            relativePath: normalized,
            pinned: false
        )

        return WriteReceipt(
            taskID: taskID,
            transactionID: UUID(),
            backupVersionID: preRestoreRecord.id,
            committedVersionID: committed.id,
            verifiedExisted: verifiedExisted,
            verifiedHash: verifiedHash,
            verifiedBytes: verifiedBytes
        )
    }

    public func currentSnapshot(relativePath: String) async throws -> FileSnapshot {
        let targetURL = try resolveURL(forRelativePath: relativePath)
        let fm = FileManager()
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: targetURL.path, isDirectory: &isDir) else {
            return .absent
        }
        guard !isDir.boolValue else {
            return FileSnapshot(existed: true, sha256: nil, bytes: 0)
        }
        let data = try Data(contentsOf: targetURL, options: .uncached)
        return FileSnapshot(
            existed: true,
            sha256: TextDiffEngine.sha256Hex(data),
            bytes: Int64(data.count)
        )
    }

    public func itemInfo(relativePath: String) async throws -> (item: FileItem, sha256: String?) {
        let normalized = normalizeRelativePath(relativePath)
        let targetURL = try resolveURL(forRelativePath: normalized)
        let fm = FileManager()
        guard let item = makeFileItem(url: targetURL, relativePath: normalized, fm: fm) else {
            throw OsmiumError.fileNotFound(normalized)
        }
        var digest: String? = nil
        if !item.isDirectory && item.size <= 32_000_000 {
            if let data = try? Data(contentsOf: targetURL, options: .uncached) {
                digest = TextDiffEngine.sha256Hex(data)
            }
        }
        return (item, digest)
    }

    // MARK: - Rename / Copy / Move / Delete

    public func renameItem(at relativePath: String, to newName: String) async throws -> FileItem {
        let normalized = normalizeRelativePath(relativePath)
        guard !normalized.isEmpty else {
            throw OsmiumError.invalidFileName(relativePath)
        }
        let validNewName = try validateItemName(newName)
        let sourceURL = try resolveURL(forRelativePath: normalized)
        let fm = FileManager()
        guard fm.fileExists(atPath: sourceURL.path) else {
            throw OsmiumError.fileNotFound(normalized)
        }

        let parentPath: String
        if let slashIdx = normalized.lastIndex(of: "/") {
            parentPath = String(normalized[..<slashIdx])
        } else {
            parentPath = ""
        }

        let newRelativePath = joinRelativePath(parent: parentPath, childName: validNewName)
        if newRelativePath == normalized {
            guard let item = makeFileItem(url: sourceURL, relativePath: normalized, fm: fm) else {
                throw OsmiumError.fileNotFound(normalized)
            }
            return item
        }

        let destURL = try resolveURL(forRelativePath: newRelativePath)
        if fm.fileExists(atPath: destURL.path) {
            throw OsmiumError.fileAlreadyExists(validNewName)
        }

        do {
            try fm.moveItem(at: sourceURL, to: destURL)
        } catch {
            throw OsmiumError.ioFailed(error.localizedDescription)
        }

        guard let renamed = makeFileItem(url: destURL, relativePath: newRelativePath, fm: fm) else {
            throw OsmiumError.fileNotFound(newRelativePath)
        }
        return renamed
    }

    public func copyItems(
        _ relativePaths: [String],
        toDirectory destinationRelativePath: String
    ) async throws -> [FileItem] {
        let destNormalized = normalizeRelativePath(destinationRelativePath)
        let destDirURL = try resolveURL(forRelativePath: destNormalized)
        let fm = FileManager()

        var destIsDir: ObjCBool = false
        guard fm.fileExists(atPath: destDirURL.path, isDirectory: &destIsDir) else {
            throw OsmiumError.fileNotFound(destNormalized)
        }
        guard destIsDir.boolValue else {
            throw OsmiumError.notADirectory(destNormalized)
        }

        var created: [FileItem] = []
        for rawSource in relativePaths {
            let sourceNormalized = normalizeRelativePath(rawSource)
            guard !sourceNormalized.isEmpty else { continue }
            let sourceURL = try resolveURL(forRelativePath: sourceNormalized)
            var sourceIsDir: ObjCBool = false
            guard fm.fileExists(atPath: sourceURL.path, isDirectory: &sourceIsDir) else {
                throw OsmiumError.fileNotFound(sourceNormalized)
            }

            if sourceIsDir.boolValue &&
                (destNormalized == sourceNormalized || destNormalized.hasPrefix(sourceNormalized + "/")) {
                throw OsmiumError.cannotMoveIntoSelf(sourceNormalized)
            }

            let targetName = uniqueCopyName(
                baseName: sourceURL.lastPathComponent,
                isDirectory: sourceIsDir.boolValue,
                inDirectoryURL: destDirURL,
                fm: fm
            )
            let targetRelativePath = joinRelativePath(parent: destNormalized, childName: targetName)
            let targetURL = try resolveURL(forRelativePath: targetRelativePath)

            do {
                try fm.copyItem(at: sourceURL, to: targetURL)
            } catch {
                throw OsmiumError.ioFailed(error.localizedDescription)
            }

            if let item = makeFileItem(url: targetURL, relativePath: targetRelativePath, fm: fm) {
                created.append(item)
            }
        }
        return created
    }

    public func moveItems(
        _ relativePaths: [String],
        toDirectory destinationRelativePath: String
    ) async throws -> [FileItem] {
        let destNormalized = normalizeRelativePath(destinationRelativePath)
        let destDirURL = try resolveURL(forRelativePath: destNormalized)
        let fm = FileManager()

        var destIsDir: ObjCBool = false
        guard fm.fileExists(atPath: destDirURL.path, isDirectory: &destIsDir) else {
            throw OsmiumError.fileNotFound(destNormalized)
        }
        guard destIsDir.boolValue else {
            throw OsmiumError.notADirectory(destNormalized)
        }

        // Pre-validate all moves before mutating disk so partial failures are minimized.
        var plans: [(sourceURL: URL, targetURL: URL, targetRel: String)] = []
        for rawSource in relativePaths {
            let sourceNormalized = normalizeRelativePath(rawSource)
            guard !sourceNormalized.isEmpty else { continue }
            let sourceURL = try resolveURL(forRelativePath: sourceNormalized)
            var sourceIsDir: ObjCBool = false
            guard fm.fileExists(atPath: sourceURL.path, isDirectory: &sourceIsDir) else {
                throw OsmiumError.fileNotFound(sourceNormalized)
            }

            if sourceIsDir.boolValue &&
                (destNormalized == sourceNormalized || destNormalized.hasPrefix(sourceNormalized + "/")) {
                throw OsmiumError.cannotMoveIntoSelf(sourceNormalized)
            }

            let itemName = sourceURL.lastPathComponent
            let targetRel = joinRelativePath(parent: destNormalized, childName: itemName)
            let targetURL = try resolveURL(forRelativePath: targetRel)

            if fm.fileExists(atPath: targetURL.path) {
                throw OsmiumError.fileAlreadyExists(itemName)
            }
            plans.append((sourceURL, targetURL, targetRel))
        }

        var moved: [FileItem] = []
        for plan in plans {
            do {
                try fm.moveItem(at: plan.sourceURL, to: plan.targetURL)
            } catch {
                throw OsmiumError.ioFailed(error.localizedDescription)
            }
            if let item = makeFileItem(url: plan.targetURL, relativePath: plan.targetRel, fm: fm) {
                moved.append(item)
            }
        }
        return moved
    }

    public func deleteItems(_ relativePaths: [String]) async throws {
        let fm = FileManager()
        var urlsToDelete: [URL] = []
        for rawPath in relativePaths {
            let normalized = normalizeRelativePath(rawPath)
            guard !normalized.isEmpty else {
                throw OsmiumError.pathOutsideWorkspace(rawPath)
            }
            let url = try resolveURL(forRelativePath: normalized)
            guard fm.fileExists(atPath: url.path) else {
                throw OsmiumError.fileNotFound(normalized)
            }
            urlsToDelete.append(url)
        }

        for url in urlsToDelete {
            do {
                try fm.removeItem(at: url)
            } catch {
                throw OsmiumError.ioFailed(error.localizedDescription)
            }
        }
    }

    // MARK: - Directories & Storage Analysis

    public func listAllDirectories() async throws -> [FileItem] {
        let fm = FileManager()
        guard let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else {
            return []
        }

        var directories: [FileItem] = []
        // nextObject() instead of for-in: DirectoryEnumerator.makeIterator() is unavailable in async contexts.
        while let element = enumerator.nextObject() {
            guard let url = element as? URL else { continue }
            let values = try? url.resourceValues(forKeys: [.isDirectoryKey])
            guard values?.isDirectory == true else { continue }
            if let rel = self.relativePath(for: url),
               let item = makeFileItem(url: url, relativePath: rel, fm: fm) {
                directories.append(item)
            }
        }
        return directories.sorted {
            $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending
        }
    }

    public func storageUsage() async throws -> StorageUsageInfo {
        let fm = FileManager()
        let volumeValues = try? rootURL.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeAvailableCapacityKey,
            .volumeTotalCapacityKey
        ])
        let availableBytes = volumeValues?.volumeAvailableCapacityForImportantUsage
            ?? Int64(volumeValues?.volumeAvailableCapacity ?? 0)
        let totalBytes = Int64(volumeValues?.volumeTotalCapacity ?? 0)

        var docsBytes: Int64 = 0
        var fileCount = 0
        var folderCount = 0
        var allFiles: [FileItem] = []

        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            // nextObject() instead of for-in: DirectoryEnumerator.makeIterator() is unavailable in async contexts.
            while let element = enumerator.nextObject() {
                guard let url = element as? URL else { continue }
                let name = url.lastPathComponent
                if name.hasPrefix(Self.tempFilePrefix) { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory == true {
                    folderCount += 1
                } else {
                    fileCount += 1
                    docsBytes += Int64(values?.fileSize ?? 0)
                    if let rel = self.relativePath(for: url),
                       let item = makeFileItem(url: url, relativePath: rel, fm: fm) {
                        allFiles.append(item)
                    }
                }
            }
        }

        let recentFiles = allFiles
            .sorted { $0.modifiedAt > $1.modifiedAt }
            .prefix(5)

        return StorageUsageInfo(
            availableBytes: max(0, availableBytes),
            totalBytes: max(0, totalBytes),
            documentsBytes: docsBytes,
            documentsFileCount: fileCount,
            documentsFolderCount: folderCount,
            recentFiles: Array(recentFiles)
        )
    }

    public func workspaceBreakdown() async throws -> WorkspaceStorageBreakdown {
        let fm = FileManager()
        var docsBytes: Int64 = 0
        var allFiles: [FileItem] = []

        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            // nextObject() instead of for-in: DirectoryEnumerator.makeIterator() is unavailable in async contexts.
            while let element = enumerator.nextObject() {
                guard let url = element as? URL else { continue }
                let name = url.lastPathComponent
                if name.hasPrefix(Self.tempFilePrefix) { continue }
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if values?.isDirectory != true {
                    docsBytes += Int64(values?.fileSize ?? 0)
                    if let rel = self.relativePath(for: url),
                       let item = makeFileItem(url: url, relativePath: rel, fm: fm) {
                        allFiles.append(item)
                    }
                }
            }
        }

        let backupsBytes: Int64
        let metadataBytes: Int64
        if let storagePaths {
            backupsBytes = directorySize(at: storagePaths.objectsDirectory, fm: fm)
                + directorySize(at: storagePaths.versionsDirectory, fm: fm)
            metadataBytes = directorySize(at: storagePaths.journalDirectory, fm: fm)
                + directorySize(at: storagePaths.stateDirectory, fm: fm)
                + directorySize(at: storagePaths.writeValidationDirectory, fm: fm)
        } else {
            backupsBytes = 0
            metadataBytes = 0
        }

        let tempBytes = directorySize(at: fm.temporaryDirectory, fm: fm)
        let largestFiles = allFiles
            .sorted { $0.size > $1.size }
            .prefix(10)

        return WorkspaceStorageBreakdown(
            documentsBytes: docsBytes,
            backupsBytes: backupsBytes,
            metadataBytes: metadataBytes,
            temporaryBytes: tempBytes,
            largestFiles: Array(largestFiles)
        )
    }

    public func clearTemporaryDirectory() async throws -> (removedCount: Int, freedBytes: Int64) {
        let fm = FileManager()
        let tempDir = fm.temporaryDirectory
        let urls = (try? fm.contentsOfDirectory(
            at: tempDir,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []
        )) ?? []

        var removedCount = 0
        var freedBytes: Int64 = 0
        for url in urls {
            let itemBytes = directorySize(at: url, fm: fm)
            do {
                try fm.removeItem(at: url)
                removedCount += 1
                freedBytes += itemBytes
            } catch {
                // Skip locked system temp files while deleting removable ones.
                continue
            }
        }
        return (removedCount, freedBytes)
    }

    // MARK: - Helpers

    private func makeFileItem(url: URL, relativePath: String, fm: FileManager) -> FileItem? {
        guard fm.fileExists(atPath: url.path) else { return nil }
        let values = try? url.resourceValues(forKeys: [
            .isDirectoryKey,
            .fileSizeKey,
            .contentModificationDateKey,
            .creationDateKey
        ])
        let isDirectory = values?.isDirectory ?? false
        let size = isDirectory ? 0 : Int64(values?.fileSize ?? 0)
        let modifiedAt = values?.contentModificationDate ?? Date.distantPast
        let createdAt = values?.creationDate

        var childCount: Int? = nil
        if isDirectory {
            let children = (try? fm.contentsOfDirectory(
                at: url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
            childCount = children.filter { !$0.lastPathComponent.hasPrefix(Self.tempFilePrefix) }.count
        }

        return FileItem(
            name: url.lastPathComponent,
            relativePath: relativePath,
            url: url,
            isDirectory: isDirectory,
            size: size,
            modifiedAt: modifiedAt,
            createdAt: createdAt,
            childCount: childCount
        )
    }

    private func sortItems(
        _ items: [FileItem],
        by sort: FileSortOption,
        ascending: Bool,
        foldersFirst: Bool
    ) -> [FileItem] {
        items.sorted { lhs, rhs in
            if foldersFirst && lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            let comparison: ComparisonResult
            switch sort {
            case .name:
                comparison = lhs.name.localizedStandardCompare(rhs.name)
            case .modifiedDate:
                if lhs.modifiedAt == rhs.modifiedAt {
                    comparison = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    comparison = lhs.modifiedAt < rhs.modifiedAt ? .orderedAscending : .orderedDescending
                }
            case .size:
                if lhs.size == rhs.size {
                    comparison = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    comparison = lhs.size < rhs.size ? .orderedAscending : .orderedDescending
                }
            case .kind:
                if lhs.fileExtension == rhs.fileExtension {
                    comparison = lhs.name.localizedStandardCompare(rhs.name)
                } else {
                    comparison = lhs.fileExtension.localizedStandardCompare(rhs.fileExtension)
                }
            }
            return ascending ? (comparison == .orderedAscending) : (comparison == .orderedDescending)
        }
    }

    private func uniqueCopyName(
        baseName: String,
        isDirectory: Bool,
        inDirectoryURL dirURL: URL,
        fm: FileManager
    ) -> String {
        let initialCandidate = dirURL.appendingPathComponent(baseName)
        if !fm.fileExists(atPath: initialCandidate.path) {
            return baseName
        }

        let url = URL(fileURLWithPath: baseName)
        let ext = isDirectory ? "" : url.pathExtension
        let stem = ext.isEmpty ? baseName : url.deletingPathExtension().lastPathComponent

        var index = 2
        while index < 10_000 {
            let candidateName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let candidateURL = dirURL.appendingPathComponent(candidateName)
            if !fm.fileExists(atPath: candidateURL.path) {
                return candidateName
            }
            index += 1
        }
        return ext.isEmpty ? "\(stem)-\(UUID().uuidString.prefix(6))" : "\(stem)-\(UUID().uuidString.prefix(6)).\(ext)"
    }

    private func directorySize(at url: URL, fm: FileManager) -> Int64 {
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            return Int64(values?.fileSize ?? 0)
        }
        guard let enumerator = fm.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
            options: []
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let itemURL as URL in enumerator {
            let values = try? itemURL.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
            if values?.isDirectory != true {
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return total
    }
}
