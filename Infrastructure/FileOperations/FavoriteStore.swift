import Foundation

/// Persistent favorites store faithful to `WQFiles` (`wq_favorites`, `wq_set_favorite`,
/// `wq_name_favorite`, `wq_move_favorite`) with canonical `/var` deduplication,
/// atomic JSON persistence, and resilience against malformed stored entries.
public actor FavoriteStore: FavoriteStoreProtocol {
    private let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL.standardizedFileURL
    }

    public init(storagePaths: StoragePaths) {
        self.fileURL = storagePaths.stateDirectory.appendingPathComponent("favorites.json")
    }

    public func allFavorites() async throws -> [FileFavorite] {
        loadValidFavorites()
    }

    public func isFavorite(path: String) async throws -> Bool {
        let canonical = POSIXFileHelpers.canonicalVarPath(path)
        return loadValidFavorites().contains { $0.path == canonical }
    }

    @discardableResult
    public func setFavorite(
        path rawPath: String,
        title: String? = nil,
        readOnly: Bool = false,
        isFavorite shouldAdd: Bool
    ) async throws -> [FileFavorite] {
        let canonical = POSIXFileHelpers.canonicalVarPath(rawPath)
        guard !canonical.isEmpty else {
            throw FileOperationError.invalidPath(rawPath)
        }

        var favorites = loadValidFavorites()
        let existingIndex = favorites.firstIndex { $0.path == canonical }

        if shouldAdd {
            if existingIndex == nil {
                let effectiveTitle: String
                if let title, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    effectiveTitle = title
                } else {
                    let leaf = POSIXFileHelpers.lastPathComponent(of: canonical)
                    effectiveTitle = leaf.isEmpty ? canonical : leaf
                }
                favorites.append(
                    FileFavorite(
                        path: canonical,
                        title: effectiveTitle,
                        customName: nil,
                        readOnly: readOnly
                    )
                )
            }
        } else if let idx = existingIndex {
            favorites.remove(at: idx)
        }

        try saveFavorites(favorites)
        return favorites
    }

    @discardableResult
    public func renameFavorite(path rawPath: String, customName: String?) async throws -> [FileFavorite] {
        let canonical = POSIXFileHelpers.canonicalVarPath(rawPath)
        var favorites = loadValidFavorites()
        guard let idx = favorites.firstIndex(where: { $0.path == canonical }) else {
            return favorites
        }

        let cleaned = cleanCustomName(customName)
        favorites[idx].customName = cleaned
        try saveFavorites(favorites)
        return favorites
    }

    @discardableResult
    public func moveFavorite(from sourceIndex: Int, to destinationIndex: Int) async throws -> Bool {
        var favorites = loadValidFavorites()
        guard favorites.indices.contains(sourceIndex),
              favorites.indices.contains(destinationIndex) else {
            return false
        }
        if sourceIndex == destinationIndex {
            return true
        }
        let item = favorites.remove(at: sourceIndex)
        favorites.insert(item, at: destinationIndex)
        try saveFavorites(favorites)
        return true
    }

    private func cleanCustomName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let collapsed = raw
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return collapsed.isEmpty ? nil : collapsed
    }

    /// Loads favorites while tolerating damaged individual entries instead of failing the whole list.
    private func loadValidFavorites() -> [FileFavorite] {
        let fm = FileManager()
        guard fm.fileExists(atPath: fileURL.path),
              let data = try? Data(contentsOf: fileURL, options: .uncached) else {
            return []
        }

        if let decoded = try? AtomicFileIO.makeDecoder().decode([FileFavorite].self, from: data) {
            return deduplicate(decoded)
        }

        // Resilient fallback: parse raw JSON array and keep every valid entry
        guard let rawArray = (try? JSONSerialization.jsonObject(with: data)) as? [Any] else {
            return []
        }
        var valid: [FileFavorite] = []
        for element in rawArray {
            guard let dict = element as? [String: Any],
                  let rawPath = dict["path"] as? String,
                  !rawPath.isEmpty else {
                continue
            }
            if let rawTitle = dict["title"], !(rawTitle is String) { continue }
            if let rawReadOnly = dict["readOnly"], !(rawReadOnly is Bool) { continue }
            if let rawName = dict["customName"] ?? dict["name"], !(rawName is String) { continue }

            let path = POSIXFileHelpers.canonicalVarPath(rawPath)
            let title = (dict["title"] as? String) ?? POSIXFileHelpers.lastPathComponent(of: path)
            let customName = cleanCustomName((dict["customName"] as? String) ?? (dict["name"] as? String))
            let readOnly = (dict["readOnly"] as? Bool) ?? false
            valid.append(FileFavorite(path: path, title: title, customName: customName, readOnly: readOnly))
        }
        return deduplicate(valid)
    }

    private func deduplicate(_ list: [FileFavorite]) -> [FileFavorite] {
        var seen = Set<String>()
        var result: [FileFavorite] = []
        for item in list {
            let canonical = POSIXFileHelpers.canonicalVarPath(item.path)
            guard !canonical.isEmpty, seen.insert(canonical).inserted else { continue }
            result.append(
                FileFavorite(
                    path: canonical,
                    title: item.title,
                    customName: cleanCustomName(item.customName),
                    readOnly: item.readOnly
                )
            )
        }
        return result
    }

    private func saveFavorites(_ favorites: [FileFavorite]) throws {
        let data = try AtomicFileIO.makeEncoder().encode(favorites)
        try AtomicFileIO.writeAtomically(data, to: fileURL)
    }
}
