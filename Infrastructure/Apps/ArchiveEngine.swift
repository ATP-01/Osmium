import Compression
import Darwin
import Foundation

// MARK: - Archive Entry & Path Traversal Defense (WQArchive + Regitela/Archive)

public enum ArchiveEntryKind: Sendable, Hashable {
    case regularFile
    case directory
    case symlink(target: String)
    case hardlink(target: String)
    case other
}

public struct ArchiveEntry: Sendable, Hashable {
    public let rawName: String
    public let kind: ArchiveEntryKind
    public let size: UInt64
    public let permissions: UInt32
    public let data: Data?

    public init(
        rawName: String,
        kind: ArchiveEntryKind,
        size: UInt64,
        permissions: UInt32 = 0o644,
        data: Data? = nil
    ) {
        self.rawName = rawName
        self.kind = kind
        self.size = size
        self.permissions = permissions
        self.data = data
    }
}

public enum ArchivePathValidator {
    public static let maxEntries = 100_000
    public static let maxPathDepth = 128
    public static let maxPathBytes = 1024

    /// Validates an archive entry path and returns a clean relative path (or nil for benign root `.`).
    /// Strictly rejects `..`, absolute paths, Windows drive letters, NUL bytes, backslash traversal, and excessive depth/length.
    public static func sanitizeRelativePath(_ rawName: String) throws -> String? {
        guard !rawName.isEmpty else {
            throw AppEngineError.unsafeArchivePath(rawName)
        }
        if rawName.contains("\0") {
            throw AppEngineError.unsafeArchivePath(rawName)
        }
        let slashed = rawName.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") {
            throw AppEngineError.unsafeArchivePath(rawName)
        }
        // Reject Windows drive prefixes like "C:/..."
        if slashed.count >= 2 {
            let secondIdx = slashed.index(after: slashed.startIndex)
            if slashed[secondIdx] == ":" {
                throw AppEngineError.unsafeArchivePath(rawName)
            }
        }

        // Allow benign leading "./" common in tar archives, but never ".." or embedded ".".
        var working = slashed
        while working.hasPrefix("./") {
            working.removeFirst(2)
        }
        while working.hasSuffix("/") {
            working.removeLast()
        }
        if working.isEmpty || working == "." {
            return nil
        }

        let rawParts = working.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        var cleanParts: [String] = []
        cleanParts.reserveCapacity(rawParts.count)

        for part in rawParts {
            if part.isEmpty { continue }
            if part == "." || part == ".." {
                throw AppEngineError.unsafeArchivePath(rawName)
            }
            if part.utf8.count > 255 {
                throw AppEngineError.unsafeArchivePath(rawName)
            }
            cleanParts.append(part)
        }

        guard !cleanParts.isEmpty else { return nil }
        if cleanParts.count > maxPathDepth {
            throw AppEngineError.unsafeArchivePath(rawName)
        }
        let joined = cleanParts.joined(separator: "/")
        if joined.utf8.count > maxPathBytes {
            throw AppEngineError.unsafeArchivePath(rawName)
        }
        return joined
    }

    /// Rejects any symlink or hardlink target that is absolute, contains `..`, or escapes the extraction root.
    public static func validateLinkTarget(entryRelativePath: String, linkTarget: String) throws {
        if linkTarget.isEmpty || linkTarget.contains("\0") {
            throw AppEngineError.unsafeArchivePath(linkTarget)
        }
        let slashed = linkTarget.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") {
            throw AppEngineError.unsafeArchivePath(linkTarget)
        }
        if slashed.count >= 2 {
            let secondIdx = slashed.index(after: slashed.startIndex)
            if slashed[secondIdx] == ":" {
                throw AppEngineError.unsafeArchivePath(linkTarget)
            }
        }
        let entryParentComponents = (entryRelativePath as NSString)
            .deletingLastPathComponent
            .split(separator: "/")
            .map(String.init)
        var depth = entryParentComponents.count
        for component in slashed.split(separator: "/").map(String.init) {
            if component == "." || component.isEmpty { continue }
            if component == ".." {
                depth -= 1
                if depth < 0 {
                    throw AppEngineError.unsafeArchivePath(linkTarget)
                }
            } else {
                depth += 1
            }
        }
    }

    /// Ensures `destinationPath` lies strictly within `rootPath` with no symlink ancestry.
    public static func ensureInsideRoot(destinationPath: String, rootPath: String) throws -> String {
        let canonicalRoot = AppPathSafety.canonicalPath(rootPath)
        let canonicalDest = AppPathSafety.canonicalPath(destinationPath)
        guard canonicalDest == canonicalRoot || canonicalDest.hasPrefix(canonicalRoot + "/") else {
            throw AppEngineError.unsafeArchivePath(destinationPath)
        }
        guard AppPathSafety.hasNoSymlinkInExistingAncestry(canonicalDest) else {
            throw AppEngineError.unsafeArchivePath(destinationPath)
        }
        return canonicalDest
    }
}

// MARK: - CRC-32 & Raw Deflate / GZIP Codec (Apple Compression Framework)

public enum ArchiveCodec {
    private static let crc32Table: [UInt32] = {
        (0..<256).map { i -> UInt32 in
            var c = UInt32(i)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    public static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data {
            let index = Int((crc ^ UInt32(byte)) & 0xFF)
            crc = crc32Table[index] ^ (crc >> 8)
        }
        return crc ^ 0xFFFF_FFFF
    }

    public static func deflateRaw(_ data: Data) throws -> Data {
        if data.isEmpty {
            // Valid empty raw DEFLATE block (final stored block, length 0).
            return Data([0x03, 0x00])
        }
        return try processStream(
            data: data,
            operation: COMPRESSION_STREAM_ENCODE,
            maxOutputBytes: UInt64(data.count) + 65536
        )
    }

    public static func inflateRaw(_ data: Data, maxOutputBytes: UInt64) throws -> Data {
        if data.isEmpty { return Data() }
        return try processStream(
            data: data,
            operation: COMPRESSION_STREAM_DECODE,
            maxOutputBytes: maxOutputBytes
        )
    }

    public static func gzipCompress(_ data: Data) throws -> Data {
        let deflated = try deflateRaw(data)
        let crc = crc32(data)
        let isize = UInt32(truncatingIfNeeded: data.count)

        var out = Data()
        out.reserveCapacity(10 + deflated.count + 8)
        // RFC 1952 header: ID1, ID2, CM=8 (deflate), FLG=0, MTIME=0, XFL=0, OS=19 (macOS/Darwin)
        out.append(contentsOf: [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0x13])
        out.append(deflated)
        appendLE32(&out, crc)
        appendLE32(&out, isize)
        return out
    }

    public static func gzipDecompress(_ data: Data, maxOutputBytes: UInt64) throws -> Data {
        guard data.count >= 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else {
            throw AppEngineError.archiveCorrupted("Invalid GZIP magic header")
        }
        let bytes = [UInt8](data)
        guard bytes[2] == 8 else {
            throw AppEngineError.unsupportedArchiveFormat("Unsupported GZIP compression method \(bytes[2])")
        }
        let flags = bytes[3]
        var offset = 10

        // FEXTRA
        if (flags & 0x04) != 0 {
            guard offset + 2 <= bytes.count else { throw AppEngineError.archiveCorrupted("Truncated GZIP FEXTRA") }
            let extraLen = Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
            offset += 2 + extraLen
        }
        // FNAME
        if (flags & 0x08) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FCOMMENT
        if (flags & 0x10) != 0 {
            while offset < bytes.count && bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC
        if (flags & 0x02) != 0 {
            offset += 2
        }
        guard offset + 8 <= bytes.count else {
            throw AppEngineError.archiveCorrupted("Truncated GZIP payload")
        }

        let payload = Data(bytes[offset..<(bytes.count - 8)])
        let decompressed = try inflateRaw(payload, maxOutputBytes: maxOutputBytes)

        let trailerOffset = bytes.count - 8
        let expectedCRC = readLE32(bytes, at: trailerOffset)
        let expectedISize = readLE32(bytes, at: trailerOffset + 4)
        let actualCRC = crc32(decompressed)
        let actualISize = UInt32(truncatingIfNeeded: decompressed.count)
        guard actualCRC == expectedCRC && actualISize == expectedISize else {
            throw AppEngineError.archiveCorrupted("GZIP checksum or length mismatch")
        }
        return decompressed
    }

    private static func processStream(
        data: Data,
        operation: compression_stream_operation,
        maxOutputBytes: UInt64
    ) throws -> Data {
        let scratch = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        defer { scratch.deallocate() }
        var stream = compression_stream(
            dst_ptr: scratch,
            dst_size: 0,
            src_ptr: scratch,
            src_size: 0,
            state: nil
        )
        guard compression_stream_init(&stream, operation, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw AppEngineError.archiveCorrupted("Failed to initialize compression stream")
        }
        defer { compression_stream_destroy(&stream) }

        let chunkSize = 65536
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: chunkSize)
        defer { dstBuffer.deallocate() }

        var output = Data()
        try data.withUnsafeBytes { rawInput in
            guard let base = rawInput.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = base
            stream.src_size = data.count

            let flags = Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
            while true {
                stream.dst_ptr = dstBuffer
                stream.dst_size = chunkSize
                let status = compression_stream_process(&stream, flags)
                let produced = chunkSize - stream.dst_size
                if produced > 0 {
                    if UInt64(output.count) + UInt64(produced) > maxOutputBytes {
                        throw AppEngineError.archiveSizeLimitExceeded(limit: maxOutputBytes)
                    }
                    output.append(dstBuffer, count: produced)
                }
                switch status {
                case COMPRESSION_STATUS_OK:
                    continue
                case COMPRESSION_STATUS_END:
                    return
                default:
                    throw AppEngineError.archiveCorrupted("Deflate/inflate stream error")
                }
            }
        }
        return output
    }

    fileprivate static func appendLE16(_ data: inout Data, _ v: UInt16) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
    }

    fileprivate static func appendLE32(_ data: inout Data, _ v: UInt32) {
        data.append(UInt8(v & 0xFF))
        data.append(UInt8((v >> 8) & 0xFF))
        data.append(UInt8((v >> 16) & 0xFF))
        data.append(UInt8((v >> 24) & 0xFF))
    }

    fileprivate static func readLE16(_ bytes: [UInt8], at offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    fileprivate static func readLE32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset])
            | (UInt32(bytes[offset + 1]) << 8)
            | (UInt32(bytes[offset + 2]) << 16)
            | (UInt32(bytes[offset + 3]) << 24)
    }

    fileprivate static func readLE64(_ bytes: [UInt8], at offset: Int) -> UInt64 {
        UInt64(readLE32(bytes, at: offset)) | (UInt64(readLE32(bytes, at: offset + 4)) << 32)
    }
}

// MARK: - Unified ZIP / TAR / TAR.GZ Engine

public enum ArchiveFormatKind: Sendable, Hashable {
    case zip
    case tar
    case tarGzip
}

public enum ArchiveEngine {
    public static let defaultMaxExtractBytes: UInt64 = 1_024 * 1_024 * 1_024 // 1 GiB

    public static func detectFormat(at url: URL) throws -> ArchiveFormatKind {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 512) ?? Data()
        return try detectFormat(data: header)
    }

    public static func detectFormat(data: Data) throws -> ArchiveFormatKind {
        let bytes = [UInt8](data)
        if bytes.count >= 4 {
            // ZIP local header, empty archive EOCD, or spanned archive marker.
            if bytes[0] == 0x50 && bytes[1] == 0x4B
                && ((bytes[2] == 0x03 && bytes[3] == 0x04)
                    || (bytes[2] == 0x05 && bytes[3] == 0x06)
                    || (bytes[2] == 0x07 && bytes[3] == 0x08)) {
                return .zip
            }
        }
        if bytes.count >= 2 && bytes[0] == 0x1F && bytes[1] == 0x8B {
            return .tarGzip
        }
        if bytes.count >= 263 {
            let ustar = String(bytes: bytes[257..<262], encoding: .ascii)
            if ustar == "ustar" {
                return .tar
            }
        }
        if bytes.count >= 512 && isValidTarChecksum(block: Array(bytes[0..<512])) {
            return .tar
        }
        throw AppEngineError.unsupportedArchiveFormat("Unrecognized archive signature")
    }

    /// Reads all archive entries (validating CRC/checksums and size limits).
    public static func readEntries(
        from url: URL,
        maxTotalBytes: UInt64 = defaultMaxExtractBytes
    ) throws -> [ArchiveEntry] {
        let raw = try Data(contentsOf: url, options: .uncached)
        let format = try detectFormat(data: raw)
        switch format {
        case .zip:
            return try readZipEntries(data: raw, maxTotalBytes: maxTotalBytes)
        case .tar:
            return try readTarEntries(data: raw, maxTotalBytes: maxTotalBytes)
        case .tarGzip:
            let tarData = try ArchiveCodec.gzipDecompress(raw, maxOutputBytes: maxTotalBytes)
            return try readTarEntries(data: tarData, maxTotalBytes: maxTotalBytes)
        }
    }

    /// Extracts entries from `archiveURL` via `mapper(cleanRelativePath) -> destinationPath?`.
    /// Strictly validates EVERY entry path and link target BEFORE writing any file to disk.
    public static func extractMapped(
        from archiveURL: URL,
        allowedRootPaths: [String],
        maxTotalBytes: UInt64 = defaultMaxExtractBytes,
        skipSymlinks: Bool = true,
        cancellation: AppCancellationToken? = nil,
        onMappedOut: ((String, ArchiveEntry) -> Void)? = nil,
        mapper: (String) -> String?
    ) throws -> (extractedFiles: Int, skippedSymlinks: Int) {
        let entries = try readEntries(from: archiveURL, maxTotalBytes: maxTotalBytes)

        // Phase 1: Validate every entry BEFORE mutating anything on disk.
        var validated: [(entry: ArchiveEntry, cleanPath: String)] = []
        validated.reserveCapacity(entries.count)
        var totalSize: UInt64 = 0

        for entry in entries {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            guard let clean = try ArchivePathValidator.sanitizeRelativePath(entry.rawName) else {
                continue
            }
            // Case-folded (stage 49): a "__macosx/" tree
            // extracted as junk staging content and was
            // then omitted from the restore uncounted.
            if clean.lowercased() == "__macosx"
                || clean.lowercased()
                    .hasPrefix("__macosx/") {
                continue
            }
            switch entry.kind {
            case .symlink(let target), .hardlink(let target):
                try ArchivePathValidator.validateLinkTarget(entryRelativePath: clean, linkTarget: target)
            case .regularFile:
                totalSize &+= entry.size
                if totalSize > maxTotalBytes {
                    throw AppEngineError.archiveSizeLimitExceeded(limit: maxTotalBytes)
                }
            case .directory, .other:
                break
            }
            validated.append((entry, clean))
        }

        let canonicalAllowedRoots = allowedRootPaths.map(AppPathSafety.canonicalPath)
        let fm = FileManager.default
        var extractedFiles = 0
        var skippedSymlinks = 0

        // Phase 2: Write mapped files safely inside allowed roots.
        for item in validated {
            if cancellation?.isCancelled == true { throw AppEngineError.cancelled }
            let entry = item.entry
            let clean = item.cleanPath

            switch entry.kind {
            case .symlink:
                if skipSymlinks {
                    skippedSymlinks += 1
                    continue
                }
                continue
            case .hardlink, .other:
                // Stage 48: counted like skipped symlinks —
                // hardlink/special entries were omitted from
                // staging with no count anywhere, so the
                // restore/export verdict read complete.
                skippedSymlinks += 1
                continue
            case .directory:
                guard let dest = mapper(clean) else {
                    onMappedOut?(clean, entry)
                    continue
                }
                let safeDest = try verifyDestination(dest, allowedRoots: canonicalAllowedRoots)
                try fm.createDirectory(atPath: safeDest, withIntermediateDirectories: true)
                // Re-verify now that intermediates exist:
                // a symlink swapped in during creation
                // must not anchor later writes.
                _ = try verifyDestination(safeDest, allowedRoots: canonicalAllowedRoots)
            case .regularFile:
                guard let dest = mapper(clean) else {
                    // Stage 63: a mapped-out regular file is
                    // content staging dropped; the caller
                    // names excluded trees (Library/Caches
                    // inside a part) instead of verifying
                    // complete over them.
                    onMappedOut?(clean, entry)
                    continue
                }
                let safeDest = try verifyDestination(dest, allowedRoots: canonicalAllowedRoots)
                let parent = (safeDest as NSString).deletingLastPathComponent
                try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
                _ = try verifyDestination(parent, allowedRoots: canonicalAllowedRoots)

                let payload = entry.data ?? Data()
                try payload.write(to: URL(fileURLWithPath: safeDest), options: .atomic)
                let safeMode = mode_t((entry.permissions & 0o777) | 0o600)
                _ = safeDest.withCString { Darwin.chmod($0, safeMode) }
                extractedFiles += 1
            }
        }

        return (extractedFiles, skippedSymlinks)
    }

    private static func verifyDestination(_ dest: String, allowedRoots: [String]) throws -> String {
        let canonicalDest = AppPathSafety.canonicalPath(dest)
        for root in allowedRoots {
            if canonicalDest == root || canonicalDest.hasPrefix(root + "/") {
                guard AppPathSafety.hasNoSymlinkInExistingAncestry(canonicalDest) else {
                    throw AppEngineError.unsafeArchivePath(dest)
                }
                return canonicalDest
            }
        }
        throw AppEngineError.unsafeArchivePath(dest)
    }

    // MARK: - ZIP Reader & Writer

    public static func createZip(entries: [ArchiveEntry], compress: Bool = true) throws -> Data {
        // Stage 69: this writer emits no ZIP64 records, so
        // counts/sizes/offsets at the ZIP64 sentinel values
        // (or past them) trapped the UInt16/UInt32
        // conversions — a staged tree with >65k entries
        // crashed export instead of failing honestly.
        let written = entries.filter {
            if case .hardlink = $0.kind { return false }
            if case .other = $0.kind { return false }
            return true
        }
        guard written.count < 0xFFFF else {
            throw AppEngineError.archiveSizeLimitExceeded(
                limit: 0xFFFE)
        }
        var output = Data()
        var centralDirectory = Data()

        for entry in entries {
            let nameBytes = Data(entry.rawName.utf8)
            guard nameBytes.count <= 0xFFFF,
                  output.count < 0xFFFF_FFFF else {
                throw AppEngineError.archiveSizeLimitExceeded(
                    limit: 0xFFFF_FFFE)
            }
            let localOffset = UInt32(output.count)
            let isDir = entry.kind == .directory
            let rawData: Data
            let externalMode: UInt32
            switch entry.kind {
            case .directory:
                rawData = Data()
                externalMode = (UInt32(S_IFDIR) | (entry.permissions & 0o777)) << 16 | 0x10
            case .symlink(let target):
                rawData = Data(target.utf8)
                externalMode = (UInt32(S_IFLNK) | 0o777) << 16
            case .regularFile:
                rawData = entry.data ?? Data()
                externalMode = (UInt32(S_IFREG) | (entry.permissions & 0o777)) << 16
            case .hardlink, .other:
                continue
            }

            let crc = ArchiveCodec.crc32(rawData)
            let method: UInt16
            let payload: Data
            if !isDir && compress && !rawData.isEmpty {
                method = 8
                payload = try ArchiveCodec.deflateRaw(rawData)
            } else {
                method = 0
                payload = rawData
            }

            guard payload.count < 0xFFFF_FFFF,
                  rawData.count < 0xFFFF_FFFF else {
                throw AppEngineError.archiveSizeLimitExceeded(
                    limit: 0xFFFF_FFFE)
            }

            // Local file header
            ArchiveCodec.appendLE32(&output, 0x0403_4B50)
            ArchiveCodec.appendLE16(&output, 20)
            ArchiveCodec.appendLE16(&output, 0x0800) // UTF-8
            ArchiveCodec.appendLE16(&output, method)
            ArchiveCodec.appendLE16(&output, 0)
            ArchiveCodec.appendLE16(&output, (1 << 5) | 1)
            ArchiveCodec.appendLE32(&output, crc)
            ArchiveCodec.appendLE32(&output, UInt32(payload.count))
            ArchiveCodec.appendLE32(&output, UInt32(rawData.count))
            ArchiveCodec.appendLE16(&output, UInt16(nameBytes.count))
            ArchiveCodec.appendLE16(&output, 0)
            output.append(nameBytes)
            output.append(payload)

            // Central directory header
            ArchiveCodec.appendLE32(&centralDirectory, 0x0201_4B50)
            ArchiveCodec.appendLE16(&centralDirectory, (3 << 8) | 20) // Unix made-by
            ArchiveCodec.appendLE16(&centralDirectory, 20)
            ArchiveCodec.appendLE16(&centralDirectory, 0x0800)
            ArchiveCodec.appendLE16(&centralDirectory, method)
            ArchiveCodec.appendLE16(&centralDirectory, 0)
            ArchiveCodec.appendLE16(&centralDirectory, (1 << 5) | 1)
            ArchiveCodec.appendLE32(&centralDirectory, crc)
            ArchiveCodec.appendLE32(&centralDirectory, UInt32(payload.count))
            ArchiveCodec.appendLE32(&centralDirectory, UInt32(rawData.count))
            ArchiveCodec.appendLE16(&centralDirectory, UInt16(nameBytes.count))
            ArchiveCodec.appendLE16(&centralDirectory, 0)
            ArchiveCodec.appendLE16(&centralDirectory, 0)
            ArchiveCodec.appendLE16(&centralDirectory, 0)
            ArchiveCodec.appendLE16(&centralDirectory, 0)
            ArchiveCodec.appendLE32(&centralDirectory, externalMode)
            ArchiveCodec.appendLE32(&centralDirectory, localOffset)
            centralDirectory.append(nameBytes)
        }

        guard output.count < 0xFFFF_FFFF,
              centralDirectory.count < 0xFFFF_FFFF else {
            throw AppEngineError.archiveSizeLimitExceeded(
                limit: 0xFFFF_FFFE)
        }
        let cdOffset = UInt32(output.count)
        let cdSize = UInt32(centralDirectory.count)
        output.append(centralDirectory)

        // End of Central Directory
        ArchiveCodec.appendLE32(&output, 0x0605_4B50)
        ArchiveCodec.appendLE16(&output, 0)
        ArchiveCodec.appendLE16(&output, 0)
        ArchiveCodec.appendLE16(&output, UInt16(written.count))
        ArchiveCodec.appendLE16(&output, UInt16(written.count))
        ArchiveCodec.appendLE32(&output, cdSize)
        ArchiveCodec.appendLE32(&output, cdOffset)
        ArchiveCodec.appendLE16(&output, 0)
        return output
    }

    private static func readZipEntries(data: Data, maxTotalBytes: UInt64) throws -> [ArchiveEntry] {
        let bytes = [UInt8](data)
        guard bytes.count >= 22 else {
            throw AppEngineError.archiveCorrupted("ZIP shorter than EOCD")
        }

        let searchStart = max(0, bytes.count - (22 + 65535))
        var eocdPos: Int?
        var index = bytes.count - 22
        while index >= searchStart {
            if ArchiveCodec.readLE32(bytes, at: index) == 0x0605_4B50 {
                let commentLen = Int(ArchiveCodec.readLE16(bytes, at: index + 20))
                if index + 22 + commentLen == bytes.count {
                    eocdPos = index
                    break
                }
            }
            index -= 1
        }
        guard let eocd = eocdPos else {
            throw AppEngineError.archiveCorrupted("ZIP end-of-central-directory not found")
        }

        let disk = ArchiveCodec.readLE16(bytes, at: eocd + 4)
        let cdDisk = ArchiveCodec.readLE16(bytes, at: eocd + 6)
        var entryCount = UInt64(ArchiveCodec.readLE16(bytes, at: eocd + 10))
        var cdSize = UInt64(ArchiveCodec.readLE32(bytes, at: eocd + 12))
        var cdOffset = UInt64(ArchiveCodec.readLE32(bytes, at: eocd + 16))

        // ZIP64 locator support
        if eocd >= 20 && ArchiveCodec.readLE32(bytes, at: eocd - 20) == 0x0706_4B50 {
            // Stage 69: a forged locator offset past
            // Int.max trapped this conversion on inspect
            // of an untrusted backup archive.
            let rec64Pos = Int(exactly: ArchiveCodec.readLE64(bytes, at: eocd - 12)) ?? -1
            if rec64Pos >= 0 && rec64Pos + 56 <= eocd - 20
                && ArchiveCodec.readLE32(bytes, at: rec64Pos) == 0x0606_4B50 {
                if entryCount == 0xFFFF { entryCount = ArchiveCodec.readLE64(bytes, at: rec64Pos + 32) }
                if cdSize == 0xFFFF_FFFF { cdSize = ArchiveCodec.readLE64(bytes, at: rec64Pos + 40) }
                if cdOffset == 0xFFFF_FFFF { cdOffset = ArchiveCodec.readLE64(bytes, at: rec64Pos + 48) }
            }
        }

        guard disk == 0 && cdDisk == 0 else {
            throw AppEngineError.unsupportedArchiveFormat("Multi-disk ZIP archives are not supported")
        }
        guard entryCount <= UInt64(ArchivePathValidator.maxEntries) else {
            throw AppEngineError.archiveCorrupted("ZIP contains too many entries")
        }
        guard cdOffset <= UInt64(bytes.count), cdSize <= UInt64(bytes.count) - cdOffset else {
            throw AppEngineError.archiveCorrupted("ZIP central directory out of range")
        }

        var pos = Int(cdOffset)
        let cdEnd = Int(cdOffset + cdSize)
        var results: [ArchiveEntry] = []
        results.reserveCapacity(Int(entryCount))
        var runningBytes: UInt64 = 0

        for _ in 0..<entryCount {
            guard pos + 46 <= cdEnd, ArchiveCodec.readLE32(bytes, at: pos) == 0x0201_4B50 else {
                throw AppEngineError.archiveCorrupted("Malformed ZIP central directory entry")
            }
            let madeBy = ArchiveCodec.readLE16(bytes, at: pos + 4)
            let flags = ArchiveCodec.readLE16(bytes, at: pos + 8)
            if (flags & 0x0001) != 0 {
                throw AppEngineError.encryptedArchiveNotSupported
            }
            let method = ArchiveCodec.readLE16(bytes, at: pos + 10)
            let expectedCRC = ArchiveCodec.readLE32(bytes, at: pos + 16)
            var compressedSize = UInt64(ArchiveCodec.readLE32(bytes, at: pos + 20))
            var uncompressedSize = UInt64(ArchiveCodec.readLE32(bytes, at: pos + 24))
            let nameLen = Int(ArchiveCodec.readLE16(bytes, at: pos + 28))
            let extraLen = Int(ArchiveCodec.readLE16(bytes, at: pos + 30))
            let commentLen = Int(ArchiveCodec.readLE16(bytes, at: pos + 32))
            let externalAttr = ArchiveCodec.readLE32(bytes, at: pos + 38)
            var localOffset = UInt64(ArchiveCodec.readLE32(bytes, at: pos + 42))

            guard pos + 46 + nameLen + extraLen + commentLen <= cdEnd else {
                throw AppEngineError.archiveCorrupted("Truncated ZIP central directory record")
            }

            // Parse ZIP64 extra field if needed.
            var extraPos = pos + 46 + nameLen
            let extraEnd = extraPos + extraLen
            while extraPos + 4 <= extraEnd {
                let xid = ArchiveCodec.readLE16(bytes, at: extraPos)
                let xlen = Int(ArchiveCodec.readLE16(bytes, at: extraPos + 2))
                guard extraPos + 4 + xlen <= extraEnd else { break }
                if xid == 0x0001 {
                    var cursor = extraPos + 4
                    let vEnd = cursor + xlen
                    if uncompressedSize == 0xFFFF_FFFF && cursor + 8 <= vEnd {
                        uncompressedSize = ArchiveCodec.readLE64(bytes, at: cursor)
                        cursor += 8
                    }
                    if compressedSize == 0xFFFF_FFFF && cursor + 8 <= vEnd {
                        compressedSize = ArchiveCodec.readLE64(bytes, at: cursor)
                        cursor += 8
                    }
                    if localOffset == 0xFFFF_FFFF && cursor + 8 <= vEnd {
                        localOffset = ArchiveCodec.readLE64(bytes, at: cursor)
                    }
                }
                extraPos += 4 + xlen
            }

            let nameSlice = Data(bytes[(pos + 46)..<(pos + 46 + nameLen)])
            guard let name = String(data: nameSlice, encoding: .utf8) ?? String(data: nameSlice, encoding: .isoLatin1) else {
                throw AppEngineError.archiveCorrupted("Invalid ZIP entry filename encoding")
            }

            pos += 46 + nameLen + extraLen + commentLen

            let unixMade = (madeBy >> 8) == 3
            let unixMode = unixMade ? (externalAttr >> 16) : 0
            let unixType = unixMode & UInt32(S_IFMT)
            let isSymlink = unixMade && unixType == UInt32(S_IFLNK)
            let isDir = name.hasSuffix("/") || name.hasSuffix("\\") || (unixMade && unixType == UInt32(S_IFDIR)) || (externalAttr & 0x10) != 0

            if isDir {
                results.append(ArchiveEntry(
                    rawName: name,
                    kind: .directory,
                    size: 0,
                    permissions: unixMade ? (unixMode & 0o777) : 0o755
                ))
                continue
            }

            guard localOffset <= UInt64(bytes.count),
                  UInt64(bytes.count) - localOffset >= 30,
                  ArchiveCodec.readLE32(bytes, at: Int(localOffset)) == 0x0403_4B50 else {
                throw AppEngineError.archiveCorrupted("Invalid local header for \(name)")
            }
            let lhNameLen = Int(ArchiveCodec.readLE16(bytes, at: Int(localOffset) + 26))
            let lhExtraLen = Int(ArchiveCodec.readLE16(bytes, at: Int(localOffset) + 28))
            let dataStart = Int(localOffset) + 30 + lhNameLen + lhExtraLen
            guard UInt64(dataStart) <= UInt64(bytes.count),
                  compressedSize <= UInt64(bytes.count - dataStart) else {
                throw AppEngineError.archiveCorrupted("Entry data out of range for \(name)")
            }

            if uncompressedSize > maxTotalBytes - runningBytes {
                throw AppEngineError.archiveSizeLimitExceeded(limit: maxTotalBytes)
            }

            let compressedSlice = Data(bytes[dataStart..<(dataStart + Int(compressedSize))])
            let decoded: Data
            switch method {
            case 0:
                guard compressedSize == uncompressedSize else {
                    throw AppEngineError.archiveCorrupted("Stored ZIP entry size mismatch for \(name)")
                }
                decoded = compressedSlice
            case 8:
                decoded = try ArchiveCodec.inflateRaw(compressedSlice, maxOutputBytes: maxTotalBytes - runningBytes)
            default:
                throw AppEngineError.unsupportedArchiveFormat("Unsupported ZIP method \(method)")
            }

            guard UInt64(decoded.count) == uncompressedSize, ArchiveCodec.crc32(decoded) == expectedCRC else {
                throw AppEngineError.archiveCorrupted("ZIP CRC or size mismatch for \(name)")
            }
            runningBytes += uncompressedSize

            if isSymlink {
                let target = String(data: decoded, encoding: .utf8) ?? ""
                results.append(ArchiveEntry(
                    rawName: name,
                    kind: .symlink(target: target),
                    size: uncompressedSize,
                    permissions: unixMode & 0o777
                ))
            } else {
                results.append(ArchiveEntry(
                    rawName: name,
                    kind: .regularFile,
                    size: uncompressedSize,
                    permissions: unixMade ? (unixMode & 0o777) : 0o644,
                    data: decoded
                ))
            }
        }

        return results
    }

    // MARK: - TAR Reader & Writer (USTAR / PAX / GNU LongName)

    public static func createTar(entries: [ArchiveEntry]) throws -> Data {
        var out = Data()
        for entry in entries {
            let nameBytes = Data(entry.rawName.utf8)
            var header = [UInt8](repeating: 0, count: 512)

            let payload: Data
            let typeFlag: UInt8
            switch entry.kind {
            case .directory:
                payload = Data()
                typeFlag = UInt8(ascii: "5")
            case .regularFile:
                payload = entry.data ?? Data()
                typeFlag = UInt8(ascii: "0")
            case .symlink(let target):
                payload = Data()
                typeFlag = UInt8(ascii: "2")
                let linkBytes = Data(target.utf8)
                guard linkBytes.count <= 100 else {
                    throw AppEngineError.archiveCorrupted("Symlink target too long for USTAR header")
                }
                for (i, b) in linkBytes.enumerated() { header[157 + i] = b }
            case .hardlink(let target):
                payload = Data()
                typeFlag = UInt8(ascii: "1")
                let linkBytes = Data(target.utf8)
                guard linkBytes.count <= 100 else {
                    throw AppEngineError.archiveCorrupted("Hardlink target too long for USTAR header")
                }
                for (i, b) in linkBytes.enumerated() { header[157 + i] = b }
            case .other:
                continue
            }

            // Stage 69: the 11-digit octal size field
            // silently truncated larger payloads into a
            // corrupt archive; refuse honestly instead.
            guard payload.count <= 0o77777777777 else {
                throw AppEngineError.archiveSizeLimitExceeded(
                    limit: 0o77777777777)
            }
            if nameBytes.count > 100 {
                // Emit GNU LongName header ('L') for paths > 100 bytes.
                try appendGNULongName(nameBytes: nameBytes, to: &out)
                for i in 0..<100 { header[i] = nameBytes[i] }
            } else {
                for (i, b) in nameBytes.enumerated() { header[i] = b }
            }

            writeOctal(Int(entry.permissions & 0o777), into: &header, offset: 100, length: 8)
            writeOctal(0, into: &header, offset: 108, length: 8)
            writeOctal(0, into: &header, offset: 116, length: 8)
            writeOctal(payload.count, into: &header, offset: 124, length: 12)
            writeOctal(Int(Date().timeIntervalSince1970), into: &header, offset: 136, length: 12)
            for i in 148..<156 { header[i] = 0x20 }
            header[156] = typeFlag

            let magic = Array("ustar\0".utf8)
            for (i, b) in magic.enumerated() { header[257 + i] = b }
            header[263] = UInt8(ascii: "0")
            header[264] = UInt8(ascii: "0")

            let checksum = header.reduce(0) { $0 + Int($1) }
            writeOctal(checksum, into: &header, offset: 148, length: 7)
            header[155] = 0x20

            out.append(contentsOf: header)
            if !payload.isEmpty {
                out.append(payload)
                let rem = payload.count % 512
                if rem != 0 {
                    out.append(contentsOf: [UInt8](repeating: 0, count: 512 - rem))
                }
            }
        }
        // Two zero blocks end a TAR archive.
        out.append(contentsOf: [UInt8](repeating: 0, count: 1024))
        return out
    }

    public static func createTarGzip(entries: [ArchiveEntry]) throws -> Data {
        let tar = try createTar(entries: entries)
        return try ArchiveCodec.gzipCompress(tar)
    }

    private static func appendGNULongName(nameBytes: Data, to out: inout Data) throws {
        var payload = nameBytes
        payload.append(0)
        guard payload.count <= 0o77777777777 else {
            throw AppEngineError.archiveSizeLimitExceeded(
                limit: 0o77777777777)
        }
        var header = [UInt8](repeating: 0, count: 512)
        let marker = Array("././@LongLink".utf8)
        for (i, b) in marker.enumerated() { header[i] = b }
        writeOctal(0o644, into: &header, offset: 100, length: 8)
        writeOctal(0, into: &header, offset: 108, length: 8)
        writeOctal(0, into: &header, offset: 116, length: 8)
        writeOctal(payload.count, into: &header, offset: 124, length: 12)
        writeOctal(0, into: &header, offset: 136, length: 12)
        for i in 148..<156 { header[i] = 0x20 }
        header[156] = UInt8(ascii: "L")
        let magic = Array("ustar  \0".utf8)
        for (i, b) in magic.enumerated() { header[257 + i] = b }
        let checksum = header.reduce(0) { $0 + Int($1) }
        writeOctal(checksum, into: &header, offset: 148, length: 7)
        header[155] = 0x20

        out.append(contentsOf: header)
        out.append(payload)
        let rem = payload.count % 512
        if rem != 0 {
            out.append(contentsOf: [UInt8](repeating: 0, count: 512 - rem))
        }
    }

    private static func writeOctal(_ value: Int, into header: inout [UInt8], offset: Int, length: Int) {
        let digits = String(value, radix: 8)
        let padded = String(repeating: "0", count: max(0, length - 1 - digits.count)) + digits
        let bytes = Array(padded.utf8.suffix(length - 1))
        for (i, b) in bytes.enumerated() {
            header[offset + i] = b
        }
        header[offset + length - 1] = 0
    }

    private static func readTarEntries(data: Data, maxTotalBytes: UInt64) throws -> [ArchiveEntry] {
        let bytes = [UInt8](data)
        var pos = 0
        var entries: [ArchiveEntry] = []
        var totalBytes: UInt64 = 0
        var nextLongName: String?
        var nextPaxPath: String?
        var nextPaxLinkPath: String?

        while pos + 512 <= bytes.count {
            let block = Array(bytes[pos..<(pos + 512)])
            pos += 512

            if block.allSatisfy({ $0 == 0 }) {
                break
            }
            guard isValidTarChecksum(block: block) else {
                throw AppEngineError.archiveCorrupted("Invalid TAR header checksum at offset \(pos - 512)")
            }

            let rawName = readTarString(block, offset: 0, length: 100)
            let prefix = readTarString(block, offset: 345, length: 155)
            let mode = UInt32(truncatingIfNeeded: parseTarNumber(block, offset: 100, length: 8))
            let size = parseTarNumber(block, offset: 124, length: 12)
            let typeFlag = block[156]
            let linkName = readTarString(block, offset: 157, length: 100)

            // Stage 69: a forged base-256 size near
            // UInt64.max trapped size + 511 / Int(size)
            // before the truncation guard could refuse.
            let remaining = UInt64(bytes.count - pos)
            let padded = ((size &+ 511) / 512) * 512
            guard size <= remaining, padded <= remaining,
                  size <= UInt64(Int.max) else {
                throw AppEngineError.archiveCorrupted("Truncated TAR payload for \(rawName)")
            }
            let payloadSlice = Data(bytes[pos..<(pos + Int(size))])
            pos += Int(padded)

            // GNU LongName
            if typeFlag == UInt8(ascii: "L") {
                nextLongName = String(data: payloadSlice, encoding: .utf8)?
                    .trimmingCharacters(in: CharacterSet(charactersIn: "\0"))
                continue
            }
            // PAX extended header
            if typeFlag == UInt8(ascii: "x") {
                let pax = parsePaxRecords(payloadSlice)
                nextPaxPath = pax["path"]
                nextPaxLinkPath = pax["linkpath"]
                continue
            }
            // Global PAX header
            if typeFlag == UInt8(ascii: "g") {
                continue
            }

            let fullName: String
            if let paxPath = nextPaxPath {
                fullName = paxPath
            } else if let gnuLong = nextLongName {
                fullName = gnuLong
            } else if !prefix.isEmpty {
                fullName = prefix + "/" + rawName
            } else {
                fullName = rawName
            }
            let effectiveLink = nextPaxLinkPath ?? linkName
            nextLongName = nil
            nextPaxPath = nil
            nextPaxLinkPath = nil

            if entries.count >= ArchivePathValidator.maxEntries {
                throw AppEngineError.archiveCorrupted("TAR contains too many entries")
            }

            switch typeFlag {
            case 0, UInt8(ascii: "0"):
                totalBytes &+= size
                if totalBytes > maxTotalBytes {
                    throw AppEngineError.archiveSizeLimitExceeded(limit: maxTotalBytes)
                }
                entries.append(ArchiveEntry(
                    rawName: fullName,
                    kind: .regularFile,
                    size: size,
                    permissions: mode & 0o777,
                    data: payloadSlice
                ))
            case UInt8(ascii: "5"):
                entries.append(ArchiveEntry(
                    rawName: fullName,
                    kind: .directory,
                    size: 0,
                    permissions: mode & 0o777
                ))
            case UInt8(ascii: "2"):
                entries.append(ArchiveEntry(
                    rawName: fullName,
                    kind: .symlink(target: effectiveLink),
                    size: 0,
                    permissions: mode & 0o777
                ))
            case UInt8(ascii: "1"):
                entries.append(ArchiveEntry(
                    rawName: fullName,
                    kind: .hardlink(target: effectiveLink),
                    size: 0,
                    permissions: mode & 0o777
                ))
            default:
                entries.append(ArchiveEntry(
                    rawName: fullName,
                    kind: .other,
                    size: 0,
                    permissions: mode & 0o777
                ))
            }
        }

        return entries
    }

    private static func readTarString(_ block: [UInt8], offset: Int, length: Int) -> String {
        var end = offset
        let limit = offset + length
        while end < limit && block[end] != 0 { end += 1 }
        return String(bytes: block[offset..<end], encoding: .utf8) ?? ""
    }

    private static func parseTarNumber(_ block: [UInt8], offset: Int, length: Int) -> UInt64 {
        // GNU base-256 extension
        if (block[offset] & 0x80) != 0 {
            var value: UInt64 = UInt64(block[offset] & 0x7F)
            for i in 1..<length {
                value = (value << 8) | UInt64(block[offset + i])
            }
            return value
        }
        let str = readTarString(block, offset: offset, length: length)
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\0")))
        return UInt64(str, radix: 8) ?? 0
    }

    private static func isValidTarChecksum(block: [UInt8]) -> Bool {
        guard block.count == 512 else { return false }
        let stored = parseTarNumber(block, offset: 148, length: 8)
        var unsignedSum: UInt64 = 0
        var signedSum: Int64 = 0
        for i in 0..<512 {
            let b: UInt8 = (i >= 148 && i < 156) ? 0x20 : block[i]
            unsignedSum += UInt64(b)
            signedSum += Int64(Int8(bitPattern: b))
        }
        return stored == unsignedSum || (signedSum >= 0 && stored == UInt64(signedSum))
    }

    private static func parsePaxRecords(_ data: Data) -> [String: String] {
        guard let text = String(data: data, encoding: .utf8) else { return [:] }
        var map: [String: String] = [:]
        var idx = text.startIndex
        while idx < text.endIndex {
            guard let space = text[idx...].firstIndex(of: " "),
                  let len = Int(text[idx..<space]),
                  // Stage 69: len must cover "<len> " itself;
                  // a shorter forged length made the body
                  // range start past its end and trapped.
                  len > text.distance(from: idx, to: space) + 1
            else { break }
            let recordBytes = text[idx...].utf8
            guard recordBytes.count >= len else { break }
            let endUTF8 = recordBytes.index(recordBytes.startIndex, offsetBy: len)
            guard let endIdx = endUTF8.samePosition(in: text) else { break }
            let bodyStart = text.index(after: space)
            let record = String(text[bodyStart..<endIdx]).trimmingCharacters(in: .newlines)
            if let eq = record.firstIndex(of: "=") {
                let key = String(record[..<eq])
                let val = String(record[record.index(after: eq)...])
                map[key] = val
            }
            idx = endIdx
        }
        return map
    }
}
