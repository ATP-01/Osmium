import Foundation

/// Where a viewer page reads and writes.
///
/// A Documents file resolves through `DocumentFileService`, which rejects paths that
/// escape the workspace root. Any other root resolves to itself: an unsupported or
/// private path surfaces its real access error from the engine instead of being
/// silently redirected into Documents.
public enum EditorFileLocation: Hashable, Sendable {
    case documents(relativePath: String)
    case absolutePath(String)

    public var fileName: String {
        switch self {
        case .documents(let relativePath):
            return URL(fileURLWithPath: relativePath).lastPathComponent
        case .absolutePath(let path):
            return URL(fileURLWithPath: path).lastPathComponent
        }
    }

    public var displayPath: String {
        switch self {
        case .documents(let relativePath):
            let trimmed = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return trimmed.isEmpty ? "Documents" : "Documents/\(trimmed)"
        case .absolutePath(let path):
            return path
        }
    }
}

/// A resolved editor target: the real file URL plus the identity used for version and
/// journal records.
public struct EditorFileTarget: Sendable, Hashable {
    public let location: EditorFileLocation
    public let url: URL
    public let assetID: String
    public let relativePath: String
    public let isInsideDocuments: Bool

    public init(
        location: EditorFileLocation,
        url: URL,
        assetID: String,
        relativePath: String,
        isInsideDocuments: Bool
    ) {
        self.location = location
        self.url = url
        self.assetID = assetID
        self.relativePath = relativePath
        self.isInsideDocuments = isInsideDocuments
    }

    public var fileName: String { url.lastPathComponent }

    public var displayPath: String { location.displayPath }

    public func writeContext(note: String?) -> EditorWriteContext {
        EditorWriteContext(assetID: assetID, relativePath: relativePath, note: note)
    }
}

public struct EditorFileResolver: Sendable {
    private let service: any FileManagerServiceProtocol

    public init(service: any FileManagerServiceProtocol) {
        self.service = service
    }

    /// Resolves a location to a real URL. Never substitutes a fallback directory: a path
    /// the sandbox cannot reach throws the underlying access error.
    public func resolve(_ location: EditorFileLocation) throws -> EditorFileTarget {
        switch location {
        case .documents(let relativePath):
            let url = try service.resolveURL(forRelativePath: relativePath)
            let normalized = relativePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return EditorFileTarget(
                location: location,
                url: url,
                assetID: Asset.documentFile(relativePath: normalized).id,
                relativePath: normalized,
                isInsideDocuments: true
            )

        case .absolutePath(let path):
            guard !path.isEmpty, !path.contains("\0"), path.hasPrefix("/") else {
                throw EditorError.invalidInput("Not an absolute file path: \(path)")
            }
            let url = URL(fileURLWithPath: path, isDirectory: false)
            if let relative = documentsRelativePath(for: url) {
                return EditorFileTarget(
                    location: location,
                    url: url,
                    assetID: Asset.documentFile(relativePath: relative).id,
                    relativePath: relative,
                    isInsideDocuments: true
                )
            }
            return EditorFileTarget(
                location: location,
                url: url,
                assetID: "editor-file:\(url.standardizedFileURL.path)",
                relativePath: url.lastPathComponent,
                isInsideDocuments: false
            )
        }
    }

    private func documentsRelativePath(for url: URL) -> String? {
        let root = service.rootURL.standardizedFileURL.resolvingSymlinksInPath().path
        let candidate = url.standardizedFileURL.resolvingSymlinksInPath().path
        let prefix = root.hasSuffix("/") ? root : root + "/"
        guard candidate.hasPrefix(prefix) else { return nil }
        let relative = String(candidate.dropFirst(prefix.count))
        return relative.isEmpty ? nil : relative
    }
}
