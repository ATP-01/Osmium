// SPDX-License-Identifier: GPL-3.0-only
// Adapted from GestaltX (GestaltX/CustomizationFiles.swift — CustomizationFiles & CustomizationFileTransaction).
// Archive extraction implemented natively over Darwin zlib with identical containment, CRC32, and size bounds.
import CryptoKit
import Foundation
import zlib

public enum CustomizationFiles {
    public static let maximumFile = 256 * 1024 * 1024
    public static let maximumTotal = 768 * 1024 * 1024
    public static let maximumEntries = 4000

    public static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func relative(_ path: String) throws -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty,
              !path.hasPrefix("/"),
              !path.contains("\\"),
              !path.contains("\0"),
              parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
              path.utf8.count < 1024 else {
            throw AppearanceError.unsafePath(path)
        }
        return path
    }

    public static func checked(_ relativePath: String, in root: URL, missing: Bool = false) throws -> URL {
        let path = try relative(relativePath)
        let fm = FileManager()
        let rootValues = try root.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
        guard rootValues.isDirectory == true, rootValues.isSymbolicLink != true else {
            throw AppearanceError.unsafePath(root.path)
        }
        var next = root
        for part in path.split(separator: "/") {
            next.appendPathComponent(String(part))
            do {
                let values = try next.resourceValues(forKeys: [.isSymbolicLinkKey])
                guard values.isSymbolicLink != true else {
                    throw AppearanceError.unsafePath(relativePath)
                }
            } catch {
                // attributesOfItem distinguishes a broken symbolic link from an absent item.
                if missing,
                   let attributes = try? fm.attributesOfItem(atPath: next.path),
                   attributes[.type] as? FileAttributeType == .typeSymbolicLink {
                    throw AppearanceError.unsafePath(relativePath)
                }
                if missing, (error as NSError).code == NSFileReadNoSuchFileError {
                    continue
                }
                throw error
            }
        }
        return next
    }

    public static func read(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true,
              values.isSymbolicLink != true,
              let size = values.fileSize,
              size >= 0,
              size <= maximumFile else {
            throw AppearanceError.sizeLimitExceeded(limit: maximumFile, actual: values.fileSize ?? -1)
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = try handle.read(upToCount: maximumFile + 1) ?? Data()
        guard data.count == size else {
            throw AppearanceError.externalModificationDetected(url.lastPathComponent)
        }
        return data
    }

    public static func tree(_ root: URL) throws -> [String: String] {
        let fm = FileManager()
        guard let iterator = fm.enumerator(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw AppearanceError.archiveInvalid("Unable to enumerate directory tree.")
        }
        var result: [String: String] = [:]
        var total = 0
        var count = 0
        for case let url as URL in iterator {
            count += 1
            guard count <= maximumEntries else {
                throw AppearanceError.sizeLimitExceeded(limit: maximumEntries, actual: count)
            }
            func normalized(_ path: String) -> String {
                path.hasPrefix("/var/") ? "/private" + path : path
            }
            let base = normalized(root.standardizedFileURL.path).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let child = normalized(url.standardizedFileURL.path)
            let prefix = "/" + base + "/"
            guard child.hasPrefix(prefix) else {
                throw AppearanceError.unsafePath(child)
            }
            let relativePath = String(child.dropFirst(prefix.count))
            _ = try checked(relativePath, in: root)
            let values = try url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey])
            if values.isDirectory == true { continue }
            guard values.isRegularFile == true else {
                throw AppearanceError.unsafePath(relativePath)
            }
            let data = try read(url)
            total += data.count
            guard total <= maximumTotal else {
                throw AppearanceError.sizeLimitExceeded(limit: maximumTotal, actual: total)
            }
            result[relativePath] = digest(data)
        }
        return result
    }

    public static func saveVerified<T: Codable>(_ object: T, to url: URL) throws {
        let data = try PropertyListEncoder().encode(object)
        try AppearanceFileIO.writeAtomicVerified(data, to: url)
    }
}

/// Pure-Swift bounded ZIP/ZIP64 extractor backed by Darwin `zlib`.
/// Enforces entry-count, per-file, total-size, symlink, path-traversal, case-collision, and CRC32 checks.
public enum SafeZipArchive {
    private struct CentralEntry {
        let path: String
        let isDirectory: Bool
        let compressionMethod: UInt16
        let generalPurposeFlag: UInt16
        let crc32: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64
        let externalAttributes: UInt32
    }

    public static func extract(_ source: URL, into root: URL) throws {
        let fm = FileManager()
        let fileSize = (try? source.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
        guard fileSize <= CustomizationFiles.maximumFile else {
            throw AppearanceError.sizeLimitExceeded(limit: CustomizationFiles.maximumFile, actual: fileSize)
        }
        guard !fm.fileExists(atPath: root.path) else {
            throw AppearanceError.unsafePath(root.path)
        }

        let archiveData = try CustomizationFiles.read(source)
        let entries = try parseCentralDirectory(archiveData)

        var seen = Set<String>()
        var expectedTotal: UInt64 = 0
        guard entries.count <= CustomizationFiles.maximumEntries else {
            throw AppearanceError.sizeLimitExceeded(limit: CustomizationFiles.maximumEntries, actual: entries.count)
        }

        for entry in entries {
            // Reject Unix symlinks: (externalAttributes >> 16) & S_IFMT == S_IFLNK (0o120000)
            let unixMode = (entry.externalAttributes >> 16) & 0o170000
            guard unixMode != 0o120000 else {
                throw AppearanceError.unsafePath(entry.path)
            }
            // Reject encrypted entries
            guard (entry.generalPurposeFlag & 0x0001) == 0 else {
                throw AppearanceError.archiveInvalid("Encrypted ZIP entries are not supported: \(entry.path)")
            }
            // Only Stored (0) and Deflate (8)
            guard entry.compressionMethod == 0 || entry.compressionMethod == 8 else {
                throw AppearanceError.archiveInvalid("Unsupported ZIP compression method \(entry.compressionMethod).")
            }
            let normalizedPath = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            _ = try CustomizationFiles.relative(normalizedPath)
            guard seen.insert(normalizedPath.precomposedStringWithCanonicalMapping.lowercased()).inserted else {
                throw AppearanceError.unsafePath("Case-colliding archive entry: \(normalizedPath)")
            }
            guard entry.uncompressedSize <= UInt64(CustomizationFiles.maximumFile) else {
                throw AppearanceError.sizeLimitExceeded(
                    limit: CustomizationFiles.maximumFile,
                    actual: Int(min(entry.uncompressedSize, UInt64(Int.max)))
                )
            }
            let (nextTotal, overflow) = expectedTotal.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, nextTotal <= UInt64(CustomizationFiles.maximumTotal) else {
                throw AppearanceError.sizeLimitExceeded(
                    limit: CustomizationFiles.maximumTotal,
                    actual: Int(min(nextTotal, UInt64(Int.max)))
                )
            }
            expectedTotal = nextTotal
        }

        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        var succeeded = false
        defer {
            if !succeeded {
                try? fm.removeItem(at: root)
            }
        }

        var totalExtracted = 0
        for entry in entries {
            try Task.checkCancellation()
            let cleanPath = entry.path.hasSuffix("/") ? String(entry.path.dropLast()) : entry.path
            let target = try CustomizationFiles.checked(cleanPath, in: root, missing: true)
            if entry.isDirectory {
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                continue
            }

            let compressedSlice = try readLocalFilePayload(archiveData, entry: entry)
            let uncompressed: Data
            if entry.compressionMethod == 0 {
                guard compressedSlice.count == Int(entry.uncompressedSize) else {
                    throw AppearanceError.archiveInvalid("Stored entry size mismatch for \(cleanPath).")
                }
                uncompressed = compressedSlice
            } else {
                uncompressed = try inflateRaw(
                    compressedSlice,
                    maxOutputBytes: min(
                        CustomizationFiles.maximumFile,
                        CustomizationFiles.maximumTotal - totalExtracted
                    )
                )
            }

            guard UInt64(uncompressed.count) == entry.uncompressedSize else {
                throw AppearanceError.archiveInvalid("Uncompressed size mismatch for \(cleanPath).")
            }
            totalExtracted += uncompressed.count
            guard totalExtracted <= CustomizationFiles.maximumTotal else {
                throw AppearanceError.sizeLimitExceeded(limit: CustomizationFiles.maximumTotal, actual: totalExtracted)
            }

            let computedCRC = crc32Value(uncompressed)
            guard computedCRC == entry.crc32 else {
                throw AppearanceError.archiveInvalid("CRC32 mismatch for \(cleanPath).")
            }

            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try uncompressed.write(to: target, options: .atomic)
        }

        succeeded = true
    }

    private static func parseCentralDirectory(_ data: Data) throws -> [CentralEntry] {
        guard data.count >= 22 else {
            throw AppearanceError.archiveInvalid("Archive is too small to contain ZIP EOCD.")
        }
        // Locate End of Central Directory (signature 0x06054b50) within last 65,557 bytes.
        let minOffset = max(0, data.count - 65_557)
        var eocdOffset: Int?
        var cursor = data.count - 22
        while cursor >= minOffset {
            if readUInt32(data, at: cursor) == 0x06054b50 {
                let commentLen = Int(readUInt16(data, at: cursor + 20))
                if cursor + 22 + commentLen == data.count {
                    eocdOffset = cursor
                    break
                }
            }
            cursor -= 1
        }
        guard let eocd = eocdOffset else {
            throw AppearanceError.archiveInvalid("Missing ZIP End of Central Directory record.")
        }

        var entryCount = UInt64(readUInt16(data, at: eocd + 10))
        var cdSize = UInt64(readUInt32(data, at: eocd + 12))
        var cdOffset = UInt64(readUInt32(data, at: eocd + 16))

        // Check ZIP64 EOCD locator (20 bytes right before EOCD, signature 0x07064b50).
        if eocd >= 20, readUInt32(data, at: eocd - 20) == 0x07064b50 {
            let zip64EOCDOffset = readUInt64(data, at: eocd - 12)
            guard data.count >= 56, zip64EOCDOffset <= UInt64(data.count - 56) else {
                throw AppearanceError.archiveInvalid("Invalid ZIP64 EOCD offset.")
            }
            let z64 = Int(zip64EOCDOffset)
            guard readUInt32(data, at: z64) == 0x06064b50 else {
                throw AppearanceError.archiveInvalid("Invalid ZIP64 EOCD signature.")
            }
            entryCount = readUInt64(data, at: z64 + 32)
            cdSize = readUInt64(data, at: z64 + 40)
            cdOffset = readUInt64(data, at: z64 + 48)
        }

        guard entryCount <= UInt64(CustomizationFiles.maximumEntries) else {
            throw AppearanceError.sizeLimitExceeded(
                limit: CustomizationFiles.maximumEntries,
                actual: Int(min(entryCount, UInt64(Int.max)))
            )
        }
        guard cdOffset <= UInt64(data.count),
              cdSize <= UInt64(data.count),
              cdOffset + cdSize <= UInt64(data.count) else {
            throw AppearanceError.archiveInvalid("ZIP Central Directory bounds exceed file length.")
        }

        var entries: [CentralEntry] = []
        entries.reserveCapacity(Int(entryCount))
        var offset = Int(cdOffset)
        let cdEnd = Int(cdOffset + cdSize)

        for _ in 0..<entryCount {
            guard offset + 46 <= cdEnd, readUInt32(data, at: offset) == 0x02014b50 else {
                throw AppearanceError.archiveInvalid("Corrupt ZIP Central Directory header.")
            }
            let flags = readUInt16(data, at: offset + 8)
            let method = readUInt16(data, at: offset + 10)
            let crc = readUInt32(data, at: offset + 16)
            var compSize = UInt64(readUInt32(data, at: offset + 20))
            var uncompSize = UInt64(readUInt32(data, at: offset + 24))
            let nameLen = Int(readUInt16(data, at: offset + 28))
            let extraLen = Int(readUInt16(data, at: offset + 30))
            let commentLen = Int(readUInt16(data, at: offset + 32))
            let externalAttr = readUInt32(data, at: offset + 38)
            var localHeaderOffset = UInt64(readUInt32(data, at: offset + 42))

            let headerEnd = offset + 46 + nameLen + extraLen + commentLen
            guard headerEnd <= cdEnd else {
                throw AppearanceError.archiveInvalid("ZIP Central Directory entry truncated.")
            }
            let nameData = data.subdata(in: (offset + 46)..<(offset + 46 + nameLen))
            guard let path = String(data: nameData, encoding: .utf8) else {
                throw AppearanceError.archiveInvalid("Non-UTF8 ZIP entry filename.")
            }

            // Parse ZIP64 extra field (header ID 0x0001) if any 32-bit field is 0xFFFFFFFF.
            if compSize == 0xFFFF_FFFF || uncompSize == 0xFFFF_FFFF || localHeaderOffset == 0xFFFF_FFFF {
                let extraStart = offset + 46 + nameLen
                let extraEnd = extraStart + extraLen
                var pos = extraStart
                while pos + 4 <= extraEnd {
                    let fieldID = readUInt16(data, at: pos)
                    let fieldSize = Int(readUInt16(data, at: pos + 2))
                    pos += 4
                    guard pos + fieldSize <= extraEnd else { break }
                    if fieldID == 0x0001 {
                        var cursor64 = pos
                        if uncompSize == 0xFFFF_FFFF, cursor64 + 8 <= pos + fieldSize {
                            uncompSize = readUInt64(data, at: cursor64)
                            cursor64 += 8
                        }
                        if compSize == 0xFFFF_FFFF, cursor64 + 8 <= pos + fieldSize {
                            compSize = readUInt64(data, at: cursor64)
                            cursor64 += 8
                        }
                        if localHeaderOffset == 0xFFFF_FFFF, cursor64 + 8 <= pos + fieldSize {
                            localHeaderOffset = readUInt64(data, at: cursor64)
                        }
                        break
                    }
                    pos += fieldSize
                }
            }

            let isDir = path.hasSuffix("/") || ((externalAttr >> 16) & 0o170000) == 0o040000
            entries.append(
                CentralEntry(
                    path: path,
                    isDirectory: isDir,
                    compressionMethod: method,
                    generalPurposeFlag: flags,
                    crc32: crc,
                    compressedSize: compSize,
                    uncompressedSize: uncompSize,
                    localHeaderOffset: localHeaderOffset,
                    externalAttributes: externalAttr
                )
            )
            offset = headerEnd
        }

        return entries
    }

    private static func readLocalFilePayload(_ data: Data, entry: CentralEntry) throws -> Data {
        guard entry.localHeaderOffset <= UInt64(data.count),
              Int(entry.localHeaderOffset) + 30 <= data.count else {
            throw AppearanceError.archiveInvalid("ZIP local file header out of bounds.")
        }
        let loc = Int(entry.localHeaderOffset)
        guard readUInt32(data, at: loc) == 0x04034b50 else {
            throw AppearanceError.archiveInvalid("Invalid ZIP local file header signature.")
        }
        let nameLen = Int(readUInt16(data, at: loc + 26))
        let extraLen = Int(readUInt16(data, at: loc + 28))
        let payloadStart = loc + 30 + nameLen + extraLen
        guard entry.compressedSize <= UInt64(data.count),
              payloadStart + Int(entry.compressedSize) <= data.count else {
            throw AppearanceError.archiveInvalid("ZIP entry payload out of bounds.")
        }
        return data.subdata(in: payloadStart..<(payloadStart + Int(entry.compressedSize)))
    }

    private static func inflateRaw(_ compressed: Data, maxOutputBytes: Int) throws -> Data {
        guard maxOutputBytes >= 0 else {
            throw AppearanceError.sizeLimitExceeded(limit: CustomizationFiles.maximumTotal, actual: CustomizationFiles.maximumTotal + 1)
        }
        if compressed.isEmpty {
            return Data()
        }

        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, zlibVersion(), Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw AppearanceError.archiveInvalid("zlib inflateInit2 failed (\(initStatus)).")
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 64 * 1024
        var chunk = [UInt8](repeating: 0, count: chunkSize)

        try compressed.withUnsafeBytes { rawInput in
            guard let basePtr = rawInput.bindMemory(to: Bytef.self).baseAddress else { return }
            stream.next_in = UnsafeMutablePointer(mutating: basePtr)
            stream.avail_in = uInt(rawInput.count)

            var status: Int32 = Z_OK
            while status != Z_STREAM_END {
                try chunk.withUnsafeMutableBytes { rawOut in
                    guard let outPtr = rawOut.bindMemory(to: Bytef.self).baseAddress else { return }
                    stream.next_out = outPtr
                    stream.avail_out = uInt(chunkSize)

                    status = zlib.inflate(&stream, Z_NO_FLUSH)
                    if status != Z_OK && status != Z_STREAM_END {
                        throw AppearanceError.archiveInvalid("zlib inflate failed (\(status)).")
                    }
                    let produced = chunkSize - Int(stream.avail_out)
                    if produced > 0 {
                        if output.count + produced > maxOutputBytes {
                            throw AppearanceError.sizeLimitExceeded(limit: maxOutputBytes, actual: output.count + produced)
                        }
                        output.append(outPtr, count: produced)
                    }
                    if status == Z_OK && produced == 0 && stream.avail_in == 0 {
                        throw AppearanceError.archiveInvalid("Truncated DEFLATE stream.")
                    }
                }
            }
        }

        return output
    }

    public static func crc32Value(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, ptr, uInt(raw.count)))
        }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        data.withUnsafeBytes { UInt16(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt16.self)) }
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        data.withUnsafeBytes { UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self)) }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        data.withUnsafeBytes { UInt64(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: UInt64.self)) }
    }
}

/// Original absence (`data == nil`) is strictly distinct from an empty file (`data == Data()`).
public struct CustomizationOriginal: Codable, Equatable, Sendable {
    public var data: Data?

    public init(data: Data?) {
        self.data = data
    }
}

public struct CustomizationJournal: Codable, Sendable {
    public var device: String
    public var originals: [String: CustomizationOriginal]

    public init(device: String, originals: [String: CustomizationOriginal] = [:]) {
        self.device = device
        self.originals = originals
    }
}

/// Ownership-safe transactional file writer & restorer adapted from GestaltX `CustomizationFileTransaction`.
/// Rollback never clobbers a newer external edit or recreates a file deleted by another writer.
public struct CustomizationFileTransaction: Sendable {
    public let root: URL
    public let storage: URL
    public let device: String
    public let beforeWrite: (@Sendable () throws -> Void)?

    public init(
        root: URL,
        storage: URL,
        device: String,
        beforeWrite: (@Sendable () throws -> Void)? = nil
    ) {
        self.root = root.standardizedFileURL
        self.storage = storage.standardizedFileURL
        self.device = device
        self.beforeWrite = beforeWrite
    }

    private var journalURL: URL {
        storage.appendingPathComponent("Originals.plist")
    }

    private func loadJournal() throws -> CustomizationJournal {
        let fm = FileManager()
        guard fm.fileExists(atPath: journalURL.path) else {
            return CustomizationJournal(device: device)
        }
        let journal = try PropertyListDecoder().decode(CustomizationJournal.self, from: Data(contentsOf: journalURL))
        guard journal.device == device else {
            throw AppearanceError.deviceMismatch(expected: device, actual: journal.device)
        }
        return journal
    }

    private func current(_ relative: String) throws -> CustomizationOriginal {
        let target = try CustomizationFiles.checked(relative, in: root, missing: true)
        let fm = FileManager()
        guard fm.fileExists(atPath: target.path) else {
            return CustomizationOriginal(data: nil)
        }
        return CustomizationOriginal(data: try CustomizationFiles.read(target))
    }

    private func write(_ original: CustomizationOriginal, to path: String) throws {
        let url = try CustomizationFiles.checked(path, in: root, missing: true)
        let fm = FileManager()
        if let data = original.data {
            try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try AppearanceFileIO.writeAtomicVerified(data, to: url)
        } else if fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
        guard try current(path) == original else {
            throw AppearanceError.externalModificationDetected(path)
        }
    }

    public func replace(_ changes: [String: Data], expected: [String: CustomizationOriginal]? = nil) throws {
        try perform(changes.mapValues { CustomizationOriginal(data: $0) }, expected: expected, savingOriginals: true)
    }

    public func restore() throws {
        try perform(try loadJournal().originals, expected: nil, savingOriginals: false)
    }

    public var hasOriginals: Bool {
        (try? !loadJournal().originals.isEmpty) ?? false
    }

    public var hasChanges: Bool {
        guard let originals = try? loadJournal().originals else { return false }
        return originals.contains { path, value in (try? current(path)) != value }
    }

    private func perform(
        _ changes: [String: CustomizationOriginal],
        expected: [String: CustomizationOriginal]?,
        savingOriginals: Bool
    ) throws {
        guard !changes.isEmpty else { return }
        var journal = try loadJournal()
        var before: [String: CustomizationOriginal] = [:]

        for path in changes.keys.sorted() {
            before[path] = try current(path)
            if let expectedValue = expected?[path], expectedValue != before[path] {
                throw AppearanceError.externalModificationDetected(path)
            }
            if savingOriginals, journal.originals[path] == nil {
                journal.originals[path] = before[path]
            }
        }

        try CustomizationFiles.saveVerified(
            before,
            to: storage.appendingPathComponent("Backups/\(UUID().uuidString).plist")
        )
        if savingOriginals {
            try CustomizationFiles.saveVerified(journal, to: journalURL)
        }
        for path in before.keys where try current(path) != before[path] {
            throw AppearanceError.externalModificationDetected(path)
        }

        var written: [String] = []
        do {
            for path in changes.keys.sorted() {
                guard try current(path) == before[path] else {
                    throw AppearanceError.externalModificationDetected(path)
                }
                written.append(path)
                try beforeWrite?()
                try write(changes[path]!, to: path)
            }
        } catch {
            var recovered = true
            for path in written.reversed() {
                do {
                    let actual = try current(path)
                    if actual == before[path] { continue }
                    // Ownership check: only roll back if the disk still holds our own transaction output.
                    guard actual == changes[path] else {
                        recovered = false
                        continue
                    }
                    try write(before[path]!, to: path)
                } catch {
                    recovered = false
                }
            }
            if !recovered {
                throw AppearanceError.externalModificationDetected(
                    "Some files could not be restored because they changed externally; the backup has been kept."
                )
            }
            throw error
        }
    }
}
