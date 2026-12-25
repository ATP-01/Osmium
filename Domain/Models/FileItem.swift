import Foundation

public enum FileSortOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case name
    case modifiedDate
    case size
    case kind

    public var id: String { rawValue }
}

public enum FileTransferOperation: String, Sendable, Hashable {
    case copy
    case move
}

public enum FileSearchScope: String, CaseIterable, Identifiable, Sendable {
    case currentFolder
    case recursive

    public var id: String { rawValue }
}

public struct FileItem: Identifiable, Hashable, Sendable {
    public var id: String { relativePath }
    public let name: String
    public let relativePath: String
    public let url: URL
    public let isDirectory: Bool
    public let size: Int64
    public let modifiedAt: Date
    public let createdAt: Date?
    public let childCount: Int?
    public let fileExtension: String

    public init(
        name: String,
        relativePath: String,
        url: URL,
        isDirectory: Bool,
        size: Int64,
        modifiedAt: Date,
        createdAt: Date? = nil,
        childCount: Int? = nil
    ) {
        self.name = name
        self.relativePath = relativePath
        self.url = url
        self.isDirectory = isDirectory
        self.size = size
        self.modifiedAt = modifiedAt
        self.createdAt = createdAt
        self.childCount = childCount
        self.fileExtension = isDirectory ? "" : URL(fileURLWithPath: name).pathExtension.lowercased()
    }

    public var parentRelativePath: String {
        guard let slashIndex = relativePath.lastIndex(of: "/") else {
            return ""
        }
        return String(relativePath[..<slashIndex])
    }

    public var isLikelyTextFile: Bool {
        guard !isDirectory else { return false }
        let knownTextExtensions: Set<String> = [
            "txt", "md", "markdown", "json", "xml", "plist", "yaml", "yml",
            "csv", "tsv", "log", "ini", "conf", "cfg", "env", "swift",
            "c", "h", "m", "mm", "cpp", "py", "sh", "zsh", "js", "ts",
            "html", "htm", "css", "sql", "strings", "toml", "rtf"
        ]
        if fileExtension.isEmpty {
            return size <= 256_000
        }
        return knownTextExtensions.contains(fileExtension)
    }

    public var systemImage: String {
        if isDirectory {
            return "folder.fill"
        }
        switch fileExtension {
        case "txt", "md", "markdown", "log", "rtf":
            return "doc.text.fill"
        case "json", "xml", "plist", "yaml", "yml", "toml", "strings":
            return "curlybraces.square.fill"
        case "swift", "c", "h", "m", "mm", "cpp", "py", "sh", "js", "ts", "html", "css", "sql":
            return "chevron.left.forwardslash.chevron.right"
        case "png", "jpg", "jpeg", "heic", "webp", "gif", "svg":
            return "photo.fill"
        case "mp4", "mov", "m4v", "webm":
            return "film.fill"
        case "mp3", "m4a", "wav", "aac", "caf", "flac":
            return "waveform"
        case "zip", "tar", "gz", "7z", "rar", "ipa", "pkpass":
            return "doc.zipper"
        case "pdf":
            return "doc.richtext.fill"
        default:
            return "doc.fill"
        }
    }
}

public struct LoadedTextFile: Sendable, Hashable {
    public let item: FileItem
    public let text: String
    public let snapshot: FileSnapshot
    public let versions: [VersionRecord]

    public init(
        item: FileItem,
        text: String,
        snapshot: FileSnapshot,
        versions: [VersionRecord]
    ) {
        self.item = item
        self.text = text
        self.snapshot = snapshot
        self.versions = versions
    }
}

public struct FileSaveResult: Sendable, Hashable {
    public let item: FileItem
    public let sha256: String
    public let bytes: Int64
    public let backupVersionID: UUID?
    public let committedVersionID: UUID?

    public init(
        item: FileItem,
        sha256: String,
        bytes: Int64,
        backupVersionID: UUID?,
        committedVersionID: UUID?
    ) {
        self.item = item
        self.sha256 = sha256
        self.bytes = bytes
        self.backupVersionID = backupVersionID
        self.committedVersionID = committedVersionID
    }
}

public struct StorageUsageInfo: Sendable, Hashable {
    public let availableBytes: Int64
    public let totalBytes: Int64
    public let documentsBytes: Int64
    public let documentsFileCount: Int
    public let documentsFolderCount: Int
    public let recentFiles: [FileItem]

    public init(
        availableBytes: Int64,
        totalBytes: Int64,
        documentsBytes: Int64,
        documentsFileCount: Int,
        documentsFolderCount: Int,
        recentFiles: [FileItem]
    ) {
        self.availableBytes = availableBytes
        self.totalBytes = totalBytes
        self.documentsBytes = documentsBytes
        self.documentsFileCount = documentsFileCount
        self.documentsFolderCount = documentsFolderCount
        self.recentFiles = recentFiles
    }

    public var usedBytes: Int64 {
        max(0, totalBytes - availableBytes)
    }

    public var usedFraction: Double {
        guard totalBytes > 0 else { return 0 }
        return min(1.0, max(0.0, Double(usedBytes) / Double(totalBytes)))
    }
}

public struct WorkspaceStorageBreakdown: Sendable, Hashable {
    public let documentsBytes: Int64
    public let backupsBytes: Int64
    public let metadataBytes: Int64
    public let temporaryBytes: Int64
    public let largestFiles: [FileItem]

    public init(
        documentsBytes: Int64,
        backupsBytes: Int64,
        metadataBytes: Int64,
        temporaryBytes: Int64,
        largestFiles: [FileItem]
    ) {
        self.documentsBytes = documentsBytes
        self.backupsBytes = backupsBytes
        self.metadataBytes = metadataBytes
        self.temporaryBytes = temporaryBytes
        self.largestFiles = largestFiles
    }

    public var totalManagedBytes: Int64 {
        documentsBytes + backupsBytes + metadataBytes + temporaryBytes
    }
}
