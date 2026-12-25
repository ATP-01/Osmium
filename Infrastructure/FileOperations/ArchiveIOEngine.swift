import Compression
import Darwin
import Foundation

// MARK: - Pure-Swift IEEE 802.3 CRC-32

enum CRC32 {
    private static let table: [UInt32] = {
        (0..<256).map { index -> UInt32 in
            var c = UInt32(index)
            for _ in 0..<8 {
                c = (c & 1) != 0 ? (0xEDB8_8320 ^ (c >> 1)) : (c >> 1)
            }
            return c
        }
    }()

    static func update(_ crc: UInt32, bytes: UnsafePointer<UInt8>, count: Int) -> UInt32 {
        var c = crc ^ 0xFFFF_FFFF
        for i in 0..<count {
            let idx = Int((c ^ UInt32(bytes[i])) & 0xFF)
            c = table[idx] ^ (c >> 8)
        }
        return c ^ 0xFFFF_FFFF
    }

    static func checksum(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return update(0, bytes: base, count: data.count)
        }
    }
}

// MARK: - ArchiveIOEngine (ZIP/ZIP64 from WQArchive.m + Mapped/Multi-Format from Regitela Archive.m)

public final class ArchiveIOEngine: ArchiveIOProtocol, Sendable {
    private static let chunkSize = 256 * 1024
    private static let zipMax32: UInt32 = 0xFFFF_FFFF
    private static let maxCentralDirectoryBytes: UInt64 = 256 * 1024 * 1024

    public init() {}

    // MARK: - Path Traversal Sanitization (`wq_zip_safe_entry_path`)

    public func sanitizeEntryPath(_ rawName: String) -> String? {
        guard !rawName.isEmpty, !rawName.contains("\0") else { return nil }
        let slashed = rawName.replacingOccurrences(of: "\\", with: "/")
        if slashed.hasPrefix("/") { return nil }
        // Reject Windows drive-letter paths like "C:/..." or "C:..."
        if slashed.count >= 2 {
            let secondIdx = slashed.index(after: slashed.startIndex)
            if slashed[secondIdx] == ":" {
                return nil
            }
        }
        var parts: [String] = []
        for rawPart in slashed.split(separator: "/", omittingEmptySubsequences: false) {
            if rawPart.isEmpty { continue }
            let part = String(rawPart)
            if part == "." || part == ".." { return nil }
            if part.utf8.count > 255 { return nil }
            parts.append(part)
        }
        return parts.isEmpty ? nil : parts.joined(separator: "/")
    }

    // MARK: - Little-Endian Helpers

    private static func append16(_ data: inout Data, _ value: UInt16) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func append32(_ data: inout Data, _ value: UInt32) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func append64(_ data: inout Data, _ value: UInt64) {
        var v = value.littleEndian
        withUnsafeBytes(of: &v) { data.append(contentsOf: $0) }
    }

    private static func read16(_ ptr: UnsafePointer<UInt8>, at offset: Int = 0) -> UInt16 {
        UInt16(ptr[offset]) | (UInt16(ptr[offset + 1]) << 8)
    }

    private static func read32(_ ptr: UnsafePointer<UInt8>, at offset: Int = 0) -> UInt32 {
        UInt32(ptr[offset])
            | (UInt32(ptr[offset + 1]) << 8)
            | (UInt32(ptr[offset + 2]) << 16)
            | (UInt32(ptr[offset + 3]) << 24)
    }

    private static func read64(_ ptr: UnsafePointer<UInt8>, at offset: Int = 0) -> UInt64 {
        UInt64(read32(ptr, at: offset)) | (UInt64(read32(ptr, at: offset + 4)) << 32)
    }

    private static func dosTime(from timestamp: time_t) -> (time: UInt16, date: UInt16) {
        var t = timestamp
        var local = tm()
        localtime_r(&t, &local)
        if local.tm_year < 80 {
            return (0, (1 << 5) | 1)
        }
        let year = min(local.tm_year, 207)
        let dosTime = UInt16(((local.tm_hour & 0x1F) << 11) | ((local.tm_min & 0x3F) << 5) | ((local.tm_sec / 2) & 0x1F))
        let dosDate = UInt16((((year - 80) & 0x7F) << 9) | (((local.tm_mon + 1) & 0x0F) << 5) | (local.tm_mday & 0x1F))
        return (dosTime, dosDate)
    }

    private static func unixTime(dosTime: UInt16, dosDate: UInt16) -> time_t {
        var tmVal = tm()
        tmVal.tm_year = Int32(((dosDate >> 9) & 0x7F) + 80)
        tmVal.tm_mon = Int32(((dosDate >> 5) & 0x0F)) - 1
        tmVal.tm_mday = Int32(dosDate & 0x1F)
        tmVal.tm_hour = Int32((dosTime >> 11) & 0x1F)
        tmVal.tm_min = Int32((dosTime >> 5) & 0x3F)
        tmVal.tm_sec = Int32((dosTime & 0x1F) * 2)
        tmVal.tm_isdst = -1
        if tmVal.tm_mon < 0 || tmVal.tm_mday == 0 {
            return 0
        }
        return mktime(&tmVal)
    }

    private static func safePosixMode(_ mode: mode_t, isDirectory: Bool) -> mode_t {
        (mode & 0o777) | (isDirectory ? 0o700 : 0o600)
    }

    // MARK: - ZIP / ZIP64 Writer (`wq_zip_write`)

    private final class ZipWrittenEntry {
        let nameData: Data
        let isDirectory: Bool
        let wide: Bool
        let method: UInt16
        let dosTime: UInt16
        let dosDate: UInt16
        let posixMode: UInt32
        var crc: UInt32 = 0
        var compressedSize: UInt64 = 0
        var uncompressedSize: UInt64 = 0
        var localHeaderOffset: UInt64 = 0

        init(
            nameData: Data,
            isDirectory: Bool,
            wide: Bool,
            method: UInt16,
            dosTime: UInt16,
            dosDate: UInt16,
            posixMode: UInt32
        ) {
            self.nameData = nameData
            self.isDirectory = isDirectory
            self.wide = wide
            self.method = method
            self.dosTime = dosTime
            self.dosDate = dosDate
            self.posixMode = posixMode
        }
    }

    public func writeZip(
        sourcePaths rawSourcePaths: [String],
        to rawZipPath: String,
        options: ArchiveWriteOptions = ArchiveWriteOptions(),
        progress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> ArchiveWriteReport {
        guard !rawSourcePaths.isEmpty else {
            throw FileOperationError.invalidPath("No source paths provided to compress.")
        }
        let zipPath = POSIXFileHelpers.canonicalVarPath(rawZipPath)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(zipPath) else {
            throw FileOperationError.invalidPath(rawZipPath)
        }

        let outFD = zipPath.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        }
        guard outFD >= 0 else {
            throw POSIXFileHelpers.mapErrno(errno, path: zipPath)
        }

        var succeeded = false
        defer {
            _ = Darwin.close(outFD)
            if !succeeded {
                _ = zipPath.withCString { Darwin.unlink($0) }
            }
        }

        let zip64From = options.limits.zip64Threshold
        var currentOffset: UInt64 = 0
        var bytesRead: UInt64 = 0
        var skippedCount = 0
        var unreadableCount = 0
        var expectedUnreadableCount = 0
        var entries: [ZipWrittenEntry] = []

        func field32(_ value: UInt64) -> UInt32 {
            value >= zip64From ? Self.zipMax32 : UInt32(value)
        }

        func writeLocalHeader(_ entry: ZipWrittenEntry) throws {
            if entries.count >= options.limits.maxEntries {
                throw FileOperationError.archiveLimitExceeded(
                    "Too many items for one ZIP (max \(options.limits.maxEntries))."
                )
            }
            entry.localHeaderOffset = currentOffset
            var header = Data()
            header.reserveCapacity(30 + entry.nameData.count + (entry.wide ? 20 : 0))
            Self.append32(&header, 0x0403_4B50)
            Self.append16(&header, entry.wide ? 45 : 20)
            Self.append16(&header, 0x0800) // UTF-8 filename flag
            Self.append16(&header, entry.method)
            Self.append16(&header, entry.dosTime)
            Self.append16(&header, entry.dosDate)
            let placeholderSize: UInt32 = entry.wide ? Self.zipMax32 : 0
            Self.append32(&header, 0) // CRC patched later
            Self.append32(&header, placeholderSize)
            Self.append32(&header, placeholderSize)
            Self.append16(&header, UInt16(entry.nameData.count))
            Self.append16(&header, entry.wide ? 20 : 0)
            header.append(entry.nameData)
            if entry.wide {
                Self.append16(&header, 0x0001)
                Self.append16(&header, 16)
                Self.append64(&header, 0)
                Self.append64(&header, 0)
            }
            let err = POSIXFileHelpers.writeDataAll(fd: outFD, data: header)
            if err != 0 {
                throw POSIXFileHelpers.mapErrno(err, path: zipPath)
            }
            currentOffset += UInt64(header.count)
            entries.append(entry)
        }

        func addRegularFile(path: String, archiveName: String, st: stat) throws {
            let (inFD, openErr) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
            if inFD < 0 {
                if options.skipUnreadable && (openErr == EACCES || openErr == EPERM) {
                    if options.expectedUnreadableNames.contains(POSIXFileHelpers.lastPathComponent(of: path)) {
                        expectedUnreadableCount += 1
                    } else {
                        unreadableCount += 1
                    }
                    return
                }
                throw POSIXFileHelpers.mapErrno(openErr, path: path)
            }
            defer { Darwin.close(inFD) }

            let nameData = Data(archiveName.utf8)
            guard nameData.count <= Int(UInt16.max) else {
                throw FileOperationError.archiveLimitExceeded("Entry name too long: \(archiveName)")
            }
            let (dt, dd) = Self.dosTime(from: st.st_mtimespec.tv_sec)
            let isZeroByte = st.st_size == 0
            let method: UInt16 = isZeroByte ? 0 : 8
            let wideThreshold = zip64From > 16 ? (zip64From - zip64From / 16) : zip64From
            let wide = UInt64(max(0, st.st_size)) >= wideThreshold

            let entry = ZipWrittenEntry(
                nameData: nameData,
                isDirectory: false,
                wide: wide,
                method: method,
                dosTime: dt,
                dosDate: dd,
                posixMode: UInt32(st.st_mode & 0o777)
            )
            try writeLocalHeader(entry)

            var crc: UInt32 = 0
            var usize: UInt64 = 0
            var csize: UInt64 = 0

            if !isZeroByte {
                let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
                let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
                defer {
                    inBuf.deallocate()
                    outBuf.deallocate()
                }

                var stream = compression_stream(
                    dst_ptr: outBuf,
                    dst_size: 0,
                    src_ptr: UnsafePointer(inBuf),
                    src_size: 0,
                    state: nil
                )
                guard compression_stream_init(&stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                    throw FileOperationError.ioFailed(path: zipPath, errno: EIO, message: "Failed to initialize deflate encoder.")
                }
                defer { compression_stream_destroy(&stream) }

                var eof = false
                while !eof {
                    if Task.isCancelled { throw FileOperationError.cancelled }
                    let n = POSIXFileHelpers.readSome(fd: inFD, buffer: inBuf, maxLength: Self.chunkSize)
                    if n < 0 {
                        throw POSIXFileHelpers.mapErrno(errno, path: path)
                    }
                    eof = (n == 0)
                    if n > 0 {
                        crc = CRC32.update(crc, bytes: inBuf, count: n)
                        usize += UInt64(n)
                        bytesRead += UInt64(n)
                    }
                    if !wide && max(usize, csize) >= UInt64(Self.zipMax32) - UInt64(2 * Self.chunkSize) {
                        throw POSIXFileHelpers.mapErrno(EFBIG, path: path)
                    }

                    stream.src_ptr = UnsafePointer(inBuf)
                    stream.src_size = n
                    let flags: Int32 = eof ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0

                    while true {
                        stream.dst_ptr = outBuf
                        stream.dst_size = Self.chunkSize
                        let status = compression_stream_process(&stream, flags)
                        if status == COMPRESSION_STATUS_ERROR {
                            throw FileOperationError.ioFailed(path: zipPath, errno: EIO, message: "Deflate compression failed.")
                        }
                        let have = Self.chunkSize - stream.dst_size
                        if have > 0 {
                            let wErr = POSIXFileHelpers.writeAll(fd: outFD, bytes: outBuf, count: have)
                            if wErr != 0 {
                                throw POSIXFileHelpers.mapErrno(wErr, path: zipPath)
                            }
                            csize += UInt64(have)
                        }
                        if status == COMPRESSION_STATUS_END {
                            break
                        }
                        if !eof && stream.src_size == 0 && stream.dst_size > 0 {
                            break
                        }
                    }
                    progress?(bytesRead)
                }
            }

            currentOffset += csize
            entry.crc = crc
            entry.compressedSize = csize
            entry.uncompressedSize = usize

            var patch = Data()
            Self.append32(&patch, crc)
            if !wide {
                Self.append32(&patch, UInt32(csize))
                Self.append32(&patch, UInt32(usize))
            }
            let patchErr = patch.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return EIO }
                return POSIXFileHelpers.pwriteAll(
                    fd: outFD,
                    bytes: base,
                    count: patch.count,
                    offset: off_t(entry.localHeaderOffset + 14)
                )
            }
            if patchErr != 0 {
                throw POSIXFileHelpers.mapErrno(patchErr, path: zipPath)
            }

            if wide {
                var patch64 = Data()
                Self.append64(&patch64, usize)
                Self.append64(&patch64, csize)
                let patch64Offset = off_t(entry.localHeaderOffset + 30 + UInt64(entry.nameData.count) + 4)
                let err64 = patch64.withUnsafeBytes { raw -> Int32 in
                    guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return EIO }
                    return POSIXFileHelpers.pwriteAll(fd: outFD, bytes: base, count: patch64.count, offset: patch64Offset)
                }
                if err64 != 0 {
                    throw POSIXFileHelpers.mapErrno(err64, path: zipPath)
                }
            }
        }

        func addPathRecursive(path: String, archiveName: String, depth: Int) throws {
            if Task.isCancelled { throw FileOperationError.cancelled }
            if depth > options.limits.maxWriteNestingDepth {
                throw FileOperationError.archiveLimitExceeded("Folders are nested too deeply (max \(options.limits.maxWriteNestingDepth)).")
            }
            let (st, statErr) = POSIXFileHelpers.lstatItemWithErrno(at: path)
            guard let st else {
                throw POSIXFileHelpers.mapErrno(statErr, path: path)
            }
            if POSIXFileHelpers.isRegularFile(st.st_mode) {
                try addRegularFile(path: path, archiveName: archiveName, st: st)
                return
            }
            if !POSIXFileHelpers.isDirectory(st.st_mode) {
                // Symlinks and special files are skipped (matches wq_zip_add)
                skippedCount += 1
                return
            }

            let dirNameData = Data((archiveName + "/").utf8)
            let (dt, dd) = Self.dosTime(from: st.st_mtimespec.tv_sec)
            let dirEntry = ZipWrittenEntry(
                nameData: dirNameData,
                isDirectory: true,
                wide: false,
                method: 0,
                dosTime: dt,
                dosDate: dd,
                posixMode: UInt32(st.st_mode & 0o777)
            )
            try writeLocalHeader(dirEntry)

            let children: [String]
            do {
                children = try POSIXFileHelpers.listDirectoryNames(at: path)
            } catch FileOperationError.permissionDenied {
                if options.skipUnreadable {
                    unreadableCount += 1
                    return
                }
                throw FileOperationError.permissionDenied(path)
            }

            for child in children.sorted(by: { $0.localizedStandardCompare($1) == .orderedAscending }) {
                let childPath = POSIXFileHelpers.appendingComponent(child, to: path)
                try addPathRecursive(path: childPath, archiveName: "\(archiveName)/\(child)", depth: depth + 1)
            }
        }

        var topNames = Set<String>()
        for rawSource in rawSourcePaths {
            let source = POSIXFileHelpers.canonicalVarPath(rawSource)
            let name = POSIXFileHelpers.lastPathComponent(of: source)
            guard !name.isEmpty, name != "/", !topNames.contains(name) else {
                throw FileOperationError.invalidPath("Duplicate or empty top-level entry name: \(rawSource)")
            }
            topNames.insert(name)
            try addPathRecursive(path: source, archiveName: name, depth: 0)
        }

        // Write Central Directory (+ ZIP64 EOCD/Locator if needed) + EOCD
        let cdStart = currentOffset
        var cd = Data()
        for entry in entries {
            var extra = Data()
            if entry.uncompressedSize >= zip64From { Self.append64(&extra, entry.uncompressedSize) }
            if entry.compressedSize >= zip64From { Self.append64(&extra, entry.compressedSize) }
            if entry.localHeaderOffset >= zip64From { Self.append64(&extra, entry.localHeaderOffset) }
            let version: UInt16 = (entry.wide || !extra.isEmpty) ? 45 : 20

            Self.append32(&cd, 0x0201_4B50)
            Self.append16(&cd, (3 << 8) | version) // Made by Unix
            Self.append16(&cd, version)
            Self.append16(&cd, 0x0800) // UTF-8
            Self.append16(&cd, entry.method)
            Self.append16(&cd, entry.dosTime)
            Self.append16(&cd, entry.dosDate)
            Self.append32(&cd, entry.crc)
            Self.append32(&cd, field32(entry.compressedSize))
            Self.append32(&cd, field32(entry.uncompressedSize))
            Self.append16(&cd, UInt16(entry.nameData.count))
            Self.append16(&cd, extra.isEmpty ? 0 : UInt16(extra.count + 4))
            Self.append16(&cd, 0) // comment len
            Self.append16(&cd, 0) // disk start
            Self.append16(&cd, 0) // internal attrs
            let fileTypeBits = UInt32(entry.isDirectory ? S_IFDIR : S_IFREG)
            let externalAttrs: UInt32 = ((fileTypeBits | entry.posixMode) << 16) | (entry.isDirectory ? 0x10 : 0)
            Self.append32(&cd, externalAttrs)
            Self.append32(&cd, field32(entry.localHeaderOffset))
            cd.append(entry.nameData)
            if !extra.isEmpty {
                Self.append16(&cd, 0x0001)
                Self.append16(&cd, UInt16(extra.count))
                cd.append(extra)
            }
        }

        let cdLength = UInt64(cd.count)
        let entryCount = UInt64(entries.count)
        if entryCount >= 0xFFFF || cdLength >= zip64From || cdStart >= zip64From {
            let recordAt = cdStart + cdLength
            Self.append32(&cd, 0x0606_4B50) // ZIP64 EOCD
            Self.append64(&cd, 44)
            Self.append16(&cd, (3 << 8) | 45)
            Self.append16(&cd, 45)
            Self.append32(&cd, 0)
            Self.append32(&cd, 0)
            Self.append64(&cd, entryCount)
            Self.append64(&cd, entryCount)
            Self.append64(&cd, cdLength)
            Self.append64(&cd, cdStart)
            Self.append32(&cd, 0x0706_4B50) // ZIP64 EOCD Locator
            Self.append32(&cd, 0)
            Self.append64(&cd, recordAt)
            Self.append32(&cd, 1)
        }

        Self.append32(&cd, 0x0605_4B50) // EOCD
        Self.append16(&cd, 0)
        Self.append16(&cd, 0)
        Self.append16(&cd, UInt16(min(entryCount, 0xFFFF)))
        Self.append16(&cd, UInt16(min(entryCount, 0xFFFF)))
        Self.append32(&cd, field32(cdLength))
        Self.append32(&cd, field32(cdStart))
        Self.append16(&cd, 0)

        let cdErr = POSIXFileHelpers.writeDataAll(fd: outFD, data: cd)
        if cdErr != 0 {
            throw POSIXFileHelpers.mapErrno(cdErr, path: zipPath)
        }
        if Darwin.fsync(outFD) != 0 {
            throw POSIXFileHelpers.mapErrno(errno, path: zipPath)
        }
        succeeded = true

        return ArchiveWriteReport(
            archivePath: zipPath,
            entryCount: entries.count,
            bytesRead: bytesRead,
            skippedCount: skippedCount,
            unreadableCount: unreadableCount,
            expectedUnreadableCount: expectedUnreadableCount
        )
    }

    // MARK: - ZIP Central Directory Reader

    private struct ZipRawEntry {
        let name: String
        let flags: UInt16
        let method: UInt16
        let dosTime: UInt16
        let dosDate: UInt16
        let madeBy: UInt16
        let crc: UInt32
        let externalAttrs: UInt32
        let compressedSize: UInt64
        let uncompressedSize: UInt64
        let localHeaderOffset: UInt64

        var isUnixMade: Bool { (madeBy >> 8) == 3 }
        var unixMode: mode_t { isUnixMade ? mode_t(externalAttrs >> 16) : 0 }
        var isSymlink: Bool { isUnixMade && POSIXFileHelpers.isSymlink(unixMode) }
        var isDirectory: Bool {
            name.hasSuffix("/") || name.hasSuffix("\\")
                || (isUnixMade && POSIXFileHelpers.isDirectory(unixMode))
                || (externalAttrs & 0x10) != 0
        }
        var isEncrypted: Bool { (flags & 0x0001) != 0 }
    }

    private func detectFormat(at path: String) throws -> ArchiveFormat {
        let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: path) }
        defer { Darwin.close(fd) }

        var magic = [UInt8](repeating: 0, count: 512)
        let n = magic.withUnsafeMutableBufferPointer { buf in
            Darwin.pread(fd, buf.baseAddress, buf.count, 0)
        }
        if n >= 4 && magic[0] == 0x50 && magic[1] == 0x4B
            && ((magic[2] == 0x03 && magic[3] == 0x04)
                || (magic[2] == 0x05 && magic[3] == 0x06)
                || (magic[2] == 0x07 && magic[3] == 0x08)) {
            return .zip
        }
        if n >= 2 && magic[0] == 0x1F && magic[1] == 0x8B {
            let lower = path.lowercased()
            if lower.hasSuffix(".tar.gz") || lower.hasSuffix(".tgz") {
                return .tarGz
            }
            return .gzip
        }
        if n >= 263,
           let ustar = String(bytes: magic[257..<262], encoding: .ascii),
           ustar == "ustar" {
            return .tar
        }
        if path.lowercased().hasSuffix(".tar") {
            return .tar
        }
        // Fallback: try ZIP (supports prepended SFX / trailing EOCD)
        return .zip
    }

    private func validateEOCDCandidate(
        fd: Int32,
        fileSize: UInt64,
        rec: UnsafePointer<UInt8>,
        eocdPos: UInt64
    ) -> (count: UInt64, cdSize: UInt64, cdOffset: UInt64)? {
        var disk = UInt64(Self.read16(rec, at: 4))
        var cdDisk = UInt64(Self.read16(rec, at: 6))
        var diskCount = UInt64(Self.read16(rec, at: 8))
        var count = UInt64(Self.read16(rec, at: 10))
        var cdSize = UInt64(Self.read32(rec, at: 12))
        var cdOffset = UInt64(Self.read32(rec, at: 16))
        let commentLen = UInt64(Self.read16(rec, at: 20))
        guard eocdPos + 22 + commentLen == fileSize else { return nil }

        var cdEnd = eocdPos
        if eocdPos >= 20 {
            var loc = [UInt8](repeating: 0, count: 20)
            let locOK = loc.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: 20, offset: off_t(eocdPos - 20)) == 0
                    && Self.read32(base, at: 0) == 0x0706_4B50
            }
            if locOK {
                let recPos = loc.withUnsafeBufferPointer { Self.read64($0.baseAddress!, at: 8) }
                guard recPos <= eocdPos - 20, eocdPos - 20 - recPos >= 56 else { return nil }
                var rec64 = [UInt8](repeating: 0, count: 56)
                let rec64OK = rec64.withUnsafeMutableBufferPointer { buf -> Bool in
                    guard let base = buf.baseAddress else { return false }
                    return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: 56, offset: off_t(recPos)) == 0
                        && Self.read32(base, at: 0) == 0x0606_4B50
                        && Self.read64(base, at: 4) == (eocdPos - 20 - recPos - 12)
                }
                guard rec64OK else { return nil }
                cdEnd = recPos
                rec64.withUnsafeBufferPointer { buf in
                    let base = buf.baseAddress!
                    if disk == 0xFFFF { disk = UInt64(Self.read32(base, at: 16)) }
                    if cdDisk == 0xFFFF { cdDisk = UInt64(Self.read32(base, at: 20)) }
                    if diskCount == 0xFFFF { diskCount = Self.read64(base, at: 24) }
                    if count == 0xFFFF { count = Self.read64(base, at: 32) }
                    if cdSize == UInt64(Self.zipMax32) { cdSize = Self.read64(base, at: 40) }
                    if cdOffset == UInt64(Self.zipMax32) { cdOffset = Self.read64(base, at: 48) }
                }
            }
        }

        // Reject multi-disk archives
        guard disk == 0, cdDisk == 0, diskCount == count else { return nil }
        guard cdOffset <= cdEnd, cdSize == cdEnd - cdOffset else { return nil }
        if count == 0 {
            guard cdSize == 0 else { return nil }
        } else {
            guard count <= cdSize / 46 else { return nil }
            var sig = [UInt8](repeating: 0, count: 4)
            let sigOK = sig.withUnsafeMutableBufferPointer { buf -> Bool in
                guard let base = buf.baseAddress else { return false }
                return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: 4, offset: off_t(cdOffset)) == 0
                    && Self.read32(base, at: 0) == 0x0201_4B50
            }
            guard sigOK else { return nil }
        }
        return (count, cdSize, cdOffset)
    }

    private func readZipDirectory(fd: Int32, fileSize: UInt64, maxEntries: Int) throws -> [ZipRawEntry] {
        let tailLen = Int(min(fileSize, UInt64(22 + 65_535)))
        guard tailLen >= 22 else {
            throw FileOperationError.archiveDamaged("Not a valid ZIP file (file too small).")
        }
        var tail = [UInt8](repeating: 0, count: tailLen)
        let tailErr = tail.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return EIO }
            return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: tailLen, offset: off_t(fileSize - UInt64(tailLen)))
        }
        guard tailErr == 0 else {
            throw FileOperationError.archiveDamaged("Unable to read ZIP trailer.")
        }

        var sawSignature = false
        var validCount = 0
        var chosen: (count: UInt64, cdSize: UInt64, cdOffset: UInt64) = (0, 0, 0)

        tail.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            var i = tailLen - 22
            while i >= 0 {
                if Self.read32(base, at: i) == 0x0605_4B50 {
                    sawSignature = true
                    let eocdPos = fileSize - UInt64(tailLen) + UInt64(i)
                    if let candidate = validateEOCDCandidate(fd: fd, fileSize: fileSize, rec: base.advanced(by: i), eocdPos: eocdPos) {
                        validCount += 1
                        if validCount == 1 {
                            chosen = candidate
                        }
                    }
                }
                i -= 1
            }
        }

        if !sawSignature {
            throw FileOperationError.archiveDamaged("Not a ZIP file (no central directory found).")
        }
        if validCount > 1 {
            throw FileOperationError.archiveDamaged("ZIP file is ambiguous (multiple valid central directories).")
        }
        if validCount == 0 || chosen.cdSize > Self.maxCentralDirectoryBytes {
            throw FileOperationError.archiveDamaged("ZIP central directory is damaged.")
        }
        if chosen.count > UInt64(maxEntries) {
            throw FileOperationError.archiveLimitExceeded("ZIP contains more than \(maxEntries) entries.")
        }

        var cd = [UInt8](repeating: 0, count: Int(max(chosen.cdSize, 1)))
        if chosen.cdSize > 0 {
            let cdErr = cd.withUnsafeMutableBufferPointer { buf -> Int32 in
                guard let base = buf.baseAddress else { return EIO }
                return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: Int(chosen.cdSize), offset: off_t(chosen.cdOffset))
            }
            guard cdErr == 0 else {
                throw FileOperationError.archiveDamaged("Unable to read ZIP central directory.")
            }
        }

        var items: [ZipRawEntry] = []
        items.reserveCapacity(Int(chosen.count))
        var pos = 0
        let cdSizeInt = Int(chosen.cdSize)

        try cd.withUnsafeBufferPointer { buf in
            let base = buf.baseAddress!
            for _ in 0..<chosen.count {
                guard pos + 46 <= cdSizeInt, Self.read32(base, at: pos) == 0x0201_4B50 else {
                    throw FileOperationError.archiveDamaged("Corrupt central directory entry.")
                }
                let p = base.advanced(by: pos)
                let nameLen = Int(Self.read16(p, at: 28))
                let extraLen = Int(Self.read16(p, at: 30))
                let commentLen = Int(Self.read16(p, at: 32))
                guard pos + 46 + nameLen + extraLen + commentLen <= cdSizeInt else {
                    throw FileOperationError.archiveDamaged("Central directory entry truncated.")
                }

                let madeBy = Self.read16(p, at: 4)
                let flags = Self.read16(p, at: 8)
                let method = Self.read16(p, at: 10)
                let dosTime = Self.read16(p, at: 12)
                let dosDate = Self.read16(p, at: 14)
                let crc = Self.read32(p, at: 16)
                var csize = UInt64(Self.read32(p, at: 20))
                var usize = UInt64(Self.read32(p, at: 24))
                let externalAttrs = Self.read32(p, at: 38)
                var offset = UInt64(Self.read32(p, at: 42))

                // Parse ZIP64 extra field (header id 0x0001)
                var xPos = 46 + nameLen
                let xEnd = xPos + extraLen
                while xPos + 4 <= xEnd {
                    let xid = Self.read16(p, at: xPos)
                    let xlen = Int(Self.read16(p, at: xPos + 2))
                    guard xPos + 4 + xlen <= xEnd else { break }
                    if xid == 0x0001 {
                        var vPos = xPos + 4
                        let vEnd = vPos + xlen
                        if usize == UInt64(Self.zipMax32), vPos + 8 <= vEnd {
                            usize = Self.read64(p, at: vPos); vPos += 8
                        }
                        if csize == UInt64(Self.zipMax32), vPos + 8 <= vEnd {
                            csize = Self.read64(p, at: vPos); vPos += 8
                        }
                        if offset == UInt64(Self.zipMax32), vPos + 8 <= vEnd {
                            offset = Self.read64(p, at: vPos)
                        }
                    }
                    xPos += 4 + xlen
                }

                let nameData = Data(bytes: p.advanced(by: 46), count: nameLen)
                let decodedName: String?
                if let utf8 = String(data: nameData, encoding: .utf8) {
                    decodedName = utf8
                } else if (flags & 0x0800) == 0 {
                    decodedName = String(data: nameData, encoding: .isoLatin1)
                } else {
                    decodedName = nil
                }
                guard let name = decodedName else {
                    throw FileOperationError.archiveDamaged("Invalid filename encoding in ZIP entry.")
                }

                items.append(
                    ZipRawEntry(
                        name: name,
                        flags: flags,
                        method: method,
                        dosTime: dosTime,
                        dosDate: dosDate,
                        madeBy: madeBy,
                        crc: crc,
                        externalAttrs: externalAttrs,
                        compressedSize: csize,
                        uncompressedSize: usize,
                        localHeaderOffset: offset
                    )
                )
                pos += 46 + nameLen + extraLen + commentLen
            }
        }

        guard pos == cdSizeInt else {
            throw FileOperationError.archiveDamaged("Central directory length mismatch.")
        }
        return items
    }

    private func extractZipEntryData(
        fd: Int32,
        fileSize: UInt64,
        entry: ZipRawEntry,
        maxBytes: UInt64,
        totalWritten: inout UInt64,
        progress: (@Sendable (UInt64) -> Void)?,
        consumeChunk: (UnsafePointer<UInt8>, Int) throws -> Void
    ) throws {
        var lh = [UInt8](repeating: 0, count: 30)
        guard entry.localHeaderOffset + 30 <= fileSize else {
            throw FileOperationError.archiveDamaged("Entry local header out of range.")
        }
        let lhErr = lh.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return EIO }
            return POSIXFileHelpers.preadAll(fd: fd, buffer: base, count: 30, offset: off_t(entry.localHeaderOffset))
        }
        guard lhErr == 0,
              lh.withUnsafeBufferPointer({ Self.read32($0.baseAddress!, at: 0) == 0x0403_4B50 }) else {
            throw FileOperationError.archiveDamaged("Invalid local file header signature.")
        }

        let lhNameLen = UInt64(lh.withUnsafeBufferPointer { Self.read16($0.baseAddress!, at: 26) })
        let lhExtraLen = UInt64(lh.withUnsafeBufferPointer { Self.read16($0.baseAddress!, at: 28) })
        let dataPos = entry.localHeaderOffset + 30 + lhNameLen + lhExtraLen
        guard dataPos <= fileSize, entry.compressedSize <= fileSize - dataPos else {
            throw FileOperationError.archiveDamaged("Entry data extends beyond end of archive.")
        }

        var crc: UInt32 = 0
        var produced: UInt64 = 0
        var remaining = entry.compressedSize
        var readPos = off_t(dataPos)

        let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
        defer { inBuf.deallocate() }

        if entry.method == 0 {
            while remaining > 0 {
                if Task.isCancelled { throw FileOperationError.cancelled }
                let chunk = Int(min(remaining, UInt64(Self.chunkSize)))
                let err = POSIXFileHelpers.preadAll(fd: fd, buffer: inBuf, count: chunk, offset: readPos)
                if err != 0 { throw FileOperationError.archiveDamaged("Unable to read stored entry bytes.") }
                readPos += off_t(chunk)
                remaining -= UInt64(chunk)

                produced += UInt64(chunk)
                if produced > entry.uncompressedSize {
                    throw FileOperationError.archiveDamaged("Stored entry larger than declared size.")
                }
                if totalWritten + UInt64(chunk) > maxBytes {
                    throw FileOperationError.archiveLimitExceeded("Archive extraction exceeds maxBytes (\(maxBytes)).")
                }
                try consumeChunk(inBuf, chunk)
                crc = CRC32.update(crc, bytes: inBuf, count: chunk)
                totalWritten += UInt64(chunk)
                progress?(totalWritten)
            }
        } else if entry.method == 8 {
            let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
            defer { outBuf.deallocate() }

            var stream = compression_stream(
                dst_ptr: outBuf,
                dst_size: 0,
                src_ptr: UnsafePointer(inBuf),
                src_size: 0,
                state: nil
            )
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw FileOperationError.ioFailed(path: nil, errno: EIO, message: "Failed to initialize inflate decoder.")
            }
            defer { compression_stream_destroy(&stream) }

            while true {
                if Task.isCancelled { throw FileOperationError.cancelled }
                if stream.src_size == 0 && remaining > 0 {
                    let chunk = Int(min(remaining, UInt64(Self.chunkSize)))
                    let err = POSIXFileHelpers.preadAll(fd: fd, buffer: inBuf, count: chunk, offset: readPos)
                    if err != 0 { throw FileOperationError.archiveDamaged("Unable to read compressed entry bytes.") }
                    readPos += off_t(chunk)
                    remaining -= UInt64(chunk)
                    stream.src_ptr = UnsafePointer(inBuf)
                    stream.src_size = chunk
                }

                let flags: Int32 = (remaining == 0 && stream.src_size == 0)
                    ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue)
                    : 0
                stream.dst_ptr = outBuf
                stream.dst_size = Self.chunkSize
                let status = compression_stream_process(&stream, flags)
                if status == COMPRESSION_STATUS_ERROR {
                    throw FileOperationError.archiveDamaged("Corrupt deflate stream in ZIP entry \(entry.name).")
                }

                let have = Self.chunkSize - stream.dst_size
                if have > 0 {
                    produced += UInt64(have)
                    if produced > entry.uncompressedSize {
                        throw FileOperationError.archiveDamaged("Decompressed entry larger than declared size.")
                    }
                    if totalWritten + UInt64(have) > maxBytes {
                        throw FileOperationError.archiveLimitExceeded("Archive extraction exceeds maxBytes (\(maxBytes)).")
                    }
                    try consumeChunk(outBuf, have)
                    crc = CRC32.update(crc, bytes: outBuf, count: have)
                    totalWritten += UInt64(have)
                    progress?(totalWritten)
                }

                if status == COMPRESSION_STATUS_END {
                    break
                }
                if have == 0 && remaining == 0 && stream.src_size == 0 {
                    if flags != 0 {
                        throw FileOperationError.archiveDamaged("Compressed data ended prematurely.")
                    }
                }
            }
        } else {
            throw FileOperationError.archiveUnsupported("Unsupported ZIP compression method \(entry.method).")
        }

        guard produced == entry.uncompressedSize && crc == entry.crc else {
            throw FileOperationError.archiveDamaged("Checksum or length mismatch for \(entry.name).")
        }
    }

    // MARK: - Public Archive Extraction (`wq_zip_extract` & `extractArchiveMapped`)

    public func extractArchive(
        at rawArchivePath: String,
        to rawDestinationDirectory: String,
        options: ArchiveExtractOptions = ArchiveExtractOptions(),
        transactionContext: FileTransactionContext? = nil,
        progress: (@Sendable (UInt64) -> Void)? = nil
    ) async throws -> ArchiveExtractReport {
        let destRoot = POSIXFileHelpers.canonicalVarPath(rawDestinationDirectory)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(destRoot) else {
            throw FileOperationError.invalidPath(rawDestinationDirectory)
        }
        try FileManager().createDirectory(atPath: destRoot, withIntermediateDirectories: true)

        return try await extractArchiveMapped(
            at: rawArchivePath,
            allowedRootDirectory: destRoot,
            options: options,
            transactionContext: transactionContext,
            progress: progress,
            mapper: { safeRelativePath in
                POSIXFileHelpers.appendingComponent(safeRelativePath, to: destRoot)
            }
        )
    }

    public func extractArchiveMapped(
        at rawArchivePath: String,
        allowedRootDirectory rawAllowedRoot: String,
        options: ArchiveExtractOptions = ArchiveExtractOptions(),
        transactionContext: FileTransactionContext? = nil,
        progress: (@Sendable (UInt64) -> Void)? = nil,
        mapper: @Sendable (String) -> String?
    ) async throws -> ArchiveExtractReport {
        let archivePath = POSIXFileHelpers.canonicalVarPath(rawArchivePath)
        let allowedRoot = POSIXFileHelpers.canonicalVarPath(rawAllowedRoot)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(archivePath),
              POSIXFileHelpers.isValidAbsolutePathGrammar(allowedRoot) else {
            throw FileOperationError.invalidPath(rawArchivePath)
        }
        try FileManager().createDirectory(atPath: allowedRoot, withIntermediateDirectories: true)

        let format = try detectFormat(at: archivePath)
        switch format {
        case .zip:
            return try await extractZipMapped(
                archivePath: archivePath,
                allowedRoot: allowedRoot,
                options: options,
                transactionContext: transactionContext,
                progress: progress,
                mapper: mapper
            )
        case .tar:
            return try await extractTarMapped(
                tarPath: archivePath,
                allowedRoot: allowedRoot,
                options: options,
                transactionContext: transactionContext,
                progress: progress,
                mapper: mapper
            )
        case .tarGz, .gzip:
            return try await extractGzipMapped(
                gzipPath: archivePath,
                allowedRoot: allowedRoot,
                options: options,
                transactionContext: transactionContext,
                progress: progress,
                mapper: mapper
            )
        }
    }

    private func validateMappedDestination(_ rawDestination: String, allowedRoot: String) throws -> String {
        let dest = POSIXFileHelpers.canonicalVarPath(rawDestination)
        guard POSIXFileHelpers.isValidAbsolutePathGrammar(dest) else {
            throw FileOperationError.pathTraversalDetected(rawDestination)
        }
        guard POSIXFileHelpers.isDescendant(dest, of: allowedRoot), dest != allowedRoot else {
            throw FileOperationError.pathOutsideRoot(dest)
        }
        try POSIXFileHelpers.verifyNoSymlinkAncestors(of: dest)
        return dest
    }

    private func extractZipMapped(
        archivePath: String,
        allowedRoot: String,
        options: ArchiveExtractOptions,
        transactionContext: FileTransactionContext?,
        progress: (@Sendable (UInt64) -> Void)?,
        mapper: @Sendable (String) -> String?
    ) async throws -> ArchiveExtractReport {
        let (fd, openErr) = POSIXFileHelpers.openRegularNoFollow(at: archivePath, flags: O_RDONLY)
        guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(openErr, path: archivePath) }
        defer { Darwin.close(fd) }

        guard let st = POSIXFileHelpers.fstatItem(fd: fd), POSIXFileHelpers.isRegularFile(st.st_mode) else {
            throw FileOperationError.unsupportedFileType(archivePath)
        }
        let fileSize = UInt64(max(0, st.st_size))
        let entries = try readZipDirectory(fd: fd, fileSize: fileSize, maxEntries: options.limits.maxEntries)

        // Pre-flight validation across EVERY entry before writing a single byte (faithful to wq_zip_extract)
        var safeNames: [String] = []
        safeNames.reserveCapacity(entries.count)
        var declaredBytes: UInt64 = 0

        for entry in entries {
            guard let safe = sanitizeEntryPath(entry.name) else {
                throw FileOperationError.pathTraversalDetected(entry.name)
            }
            let depth = safe.split(separator: "/").count
            if depth > options.limits.maxPathDepth || safe.utf8.count > options.limits.maxPathBytes {
                throw FileOperationError.archiveLimitExceeded("Path too deep or too long: \(entry.name)")
            }
            if entry.isEncrypted {
                throw FileOperationError.archiveUnsupported("Encrypted ZIP entries are not supported.")
            }
            if !entry.isDirectory && !entry.isSymlink && entry.method != 0 && entry.method != 8 {
                throw FileOperationError.archiveUnsupported("Unsupported ZIP compression method \(entry.method).")
            }
            if entry.method == 0 && !entry.isDirectory && entry.compressedSize != entry.uncompressedSize {
                throw FileOperationError.archiveDamaged("Stored entry size mismatch for \(entry.name).")
            }
            let (sum, overflow) = declaredBytes.addingReportingOverflow(entry.uncompressedSize)
            if overflow || sum > options.limits.maxUncompressedBytes {
                throw FileOperationError.archiveLimitExceeded("Declared uncompressed size exceeds limit.")
            }
            declaredBytes = sum
            safeNames.append(safe)
        }

        let fm = FileManager()
        var extractedFiles = 0
        var skippedEntries = 0
        var bytesWritten: UInt64 = 0
        var extractedPaths: [String] = []
        var backupVersionIDs: [UUID] = []
        var deferredDirModes: [String: mode_t] = [:]

        for (idx, entry) in entries.enumerated() {
            if Task.isCancelled { throw FileOperationError.cancelled }
            var rel = safeNames[idx]
            if options.ignoreMacOSMetadata && (rel == "__MACOSX" || rel.hasPrefix("__MACOSX/")) {
                skippedEntries += 1
                continue
            }
            if entry.isSymlink {
                skippedEntries += 1
                continue
            }

            if !entry.isDirectory && options.remapContainerMetadata &&
                POSIXFileHelpers.lastPathComponent(of: rel) == ArchiveWriteOptions.containerMetadataName {
                let dirPart = POSIXFileHelpers.parentPath(of: rel)
                if dirPart.isEmpty || dirPart == "." {
                    rel = ArchiveWriteOptions.containerMetadataStandIn
                } else {
                    rel = POSIXFileHelpers.appendingComponent(ArchiveWriteOptions.containerMetadataStandIn, to: dirPart)
                }
            }

            guard let rawMapped = mapper(rel) else {
                skippedEntries += 1
                continue
            }
            let target = try validateMappedDestination(rawMapped, allowedRoot: allowedRoot)

            if entry.isDirectory {
                try fm.createDirectory(atPath: target, withIntermediateDirectories: true)
                if entry.isUnixMade && POSIXFileHelpers.isDirectory(entry.unixMode) {
                    deferredDirModes[target] = Self.safePosixMode(entry.unixMode, isDirectory: true)
                }
                continue
            }

            let parentDir = POSIXFileHelpers.parentPath(of: target)
            try fm.createDirectory(atPath: parentDir, withIntermediateDirectories: true)
            try POSIXFileHelpers.verifyNoSymlinkAncestors(of: parentDir)

            let targetExists = POSIXFileHelpers.lstatItem(at: target) != nil
            if targetExists && !options.overwriteExisting {
                throw FileOperationError.alreadyExists(target)
            }

            var prepared: PreparedFileTransaction?
            if targetExists {
                prepared = try await FileTransactionBridge.prepareMutation(
                    at: target,
                    expectedAfterExisted: true,
                    backupDirection: .preWriteBackup,
                    context: transactionContext
                )
                await FileTransactionBridge.markWriting(&prepared, context: transactionContext)
            }

            // Stage into sibling temp file so partial extractions never corrupt target
            let stagePath = POSIXFileHelpers.appendingComponent(".osmium-extract-\(UUID().uuidString)", to: parentDir)
            let outFD = stagePath.withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
            }
            guard outFD >= 0 else {
                let err = POSIXFileHelpers.mapErrno(errno, path: stagePath)
                await FileTransactionBridge.markFailed(&prepared, error: err, context: transactionContext)
                throw err
            }

            var stagedOK = false
            defer {
                _ = Darwin.close(outFD)
                if !stagedOK {
                    _ = stagePath.withCString { Darwin.unlink($0) }
                }
            }

            do {
                try extractZipEntryData(
                    fd: fd,
                    fileSize: fileSize,
                    entry: entry,
                    maxBytes: options.limits.maxUncompressedBytes,
                    totalWritten: &bytesWritten,
                    progress: progress
                ) { bytes, count in
                    let wErr = POSIXFileHelpers.writeAll(fd: outFD, bytes: bytes, count: count)
                    if wErr != 0 {
                        throw POSIXFileHelpers.mapErrno(wErr, path: stagePath)
                    }
                }

                let when = Self.unixTime(dosTime: entry.dosTime, dosDate: entry.dosDate)
                if when > 0 {
                    let times = [timeval(tv_sec: when, tv_usec: 0), timeval(tv_sec: when, tv_usec: 0)]
                    _ = times.withUnsafeBufferPointer { Darwin.futimes(outFD, $0.baseAddress) }
                }
                if entry.isUnixMade && POSIXFileHelpers.isRegularFile(entry.unixMode) {
                    _ = Darwin.fchmod(outFD, Self.safePosixMode(entry.unixMode, isDirectory: false))
                }
                if Darwin.fsync(outFD) != 0 {
                    throw POSIXFileHelpers.mapErrno(errno, path: stagePath)
                }

                let (dirFD, dirErr) = POSIXFileHelpers.openDirectoryNoFollow(at: parentDir)
                guard dirFD >= 0 else { throw POSIXFileHelpers.mapErrno(dirErr, path: parentDir) }
                defer { Darwin.close(dirFD) }

                let stageLeaf = POSIXFileHelpers.lastPathComponent(of: stagePath)
                let targetLeaf = POSIXFileHelpers.lastPathComponent(of: target)
                let renameRC = stageLeaf.withCString { cSrc in
                    targetLeaf.withCString { cDst in
                        if options.overwriteExisting {
                            return Darwin.renameat(dirFD, cSrc, dirFD, cDst)
                        } else {
                            return Darwin.renameatx_np(dirFD, cSrc, dirFD, cDst, UInt32(RENAME_EXCL))
                        }
                    }
                }
                if renameRC != 0 {
                    throw POSIXFileHelpers.mapErrno(errno, path: target)
                }
                stagedOK = true
                _ = POSIXFileHelpers.syncDirectory(fd: dirFD)

                if targetExists {
                    _ = try await FileTransactionBridge.commitMutation(&prepared, finalExisted: true, context: transactionContext)
                    if let vid = prepared?.backupVersionID { backupVersionIDs.append(vid) }
                }

                extractedFiles += 1
                extractedPaths.append(target)
            } catch {
                await FileTransactionBridge.markFailed(&prepared, error: error, context: transactionContext)
                throw error
            }
        }

        // Apply Unix directory modes deepest-first (faithful to wq_zip_extract)
        for dir in deferredDirModes.keys.sorted(by: { $0.count > $1.count }) {
            if let st = POSIXFileHelpers.lstatItem(at: dir), POSIXFileHelpers.isDirectory(st.st_mode),
               let mode = deferredDirModes[dir] {
                _ = dir.withCString { Darwin.chmod($0, mode) }
            }
        }

        return ArchiveExtractReport(
            extractedFiles: extractedFiles,
            skippedEntries: skippedEntries,
            bytesWritten: bytesWritten,
            extractedPaths: extractedPaths,
            backupVersionIDs: backupVersionIDs
        )
    }

    // MARK: - Pure-Swift TAR & GZIP Support

    private func inflateGzipToFile(from gzipPath: String, to outputPath: String, maxBytes: UInt64) throws -> String? {
        let data = try Data(contentsOf: URL(fileURLWithPath: gzipPath), options: .uncached)
        guard data.count >= 18 else {
            throw FileOperationError.archiveDamaged("GZIP file too small.")
        }
        guard data[0] == 0x1F, data[1] == 0x8B, data[2] == 8 else {
            throw FileOperationError.archiveDamaged("Invalid GZIP header.")
        }
        let flg = data[3]
        var pos = 10
        if (flg & 0x04) != 0 { // FEXTRA
            guard pos + 2 <= data.count else { throw FileOperationError.archiveDamaged("Truncated GZIP FEXTRA.") }
            let xlen = Int(data[pos]) | (Int(data[pos + 1]) << 8)
            pos += 2 + xlen
        }
        var embeddedName: String?
        if (flg & 0x08) != 0 { // FNAME
            let start = pos
            while pos < data.count && data[pos] != 0 { pos += 1 }
            guard pos < data.count else { throw FileOperationError.archiveDamaged("Unterminated GZIP FNAME.") }
            embeddedName = String(data: data[start..<pos], encoding: .utf8)
            pos += 1
        }
        if (flg & 0x10) != 0 { // FCOMMENT
            while pos < data.count && data[pos] != 0 { pos += 1 }
            guard pos < data.count else { throw FileOperationError.archiveDamaged("Unterminated GZIP FCOMMENT.") }
            pos += 1
        }
        if (flg & 0x02) != 0 { // FHCRC
            pos += 2
        }
        guard pos + 8 <= data.count else {
            throw FileOperationError.archiveDamaged("Truncated GZIP payload.")
        }

        let trailerPos = data.count - 8
        let expectedCRC: UInt32 = data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            return Self.read32(base, at: trailerPos)
        }
        let expectedISize: UInt32 = data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            return Self.read32(base, at: trailerPos + 4)
        }

        let outFD = outputPath.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard outFD >= 0 else { throw POSIXFileHelpers.mapErrno(errno, path: outputPath) }
        defer { Darwin.close(outFD) }

        let outBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
        defer { outBuf.deallocate() }

        var crc: UInt32 = 0
        var totalWritten: UInt64 = 0

        try data.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            let payloadPtr = base.advanced(by: pos)
            let payloadLen = trailerPos - pos

            var stream = compression_stream(
                dst_ptr: outBuf,
                dst_size: 0,
                src_ptr: payloadPtr,
                src_size: payloadLen,
                state: nil
            )
            guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
                throw FileOperationError.ioFailed(path: gzipPath, errno: EIO, message: "Failed to init GZIP inflate.")
            }
            defer { compression_stream_destroy(&stream) }

            while true {
                if Task.isCancelled { throw FileOperationError.cancelled }
                stream.dst_ptr = outBuf
                stream.dst_size = Self.chunkSize
                let status = compression_stream_process(&stream, Int32(COMPRESSION_STREAM_FINALIZE.rawValue))
                if status == COMPRESSION_STATUS_ERROR {
                    throw FileOperationError.archiveDamaged("Corrupt GZIP stream.")
                }
                let have = Self.chunkSize - stream.dst_size
                if have > 0 {
                    totalWritten += UInt64(have)
                    if totalWritten > maxBytes {
                        throw FileOperationError.archiveLimitExceeded("GZIP payload exceeds maxBytes.")
                    }
                    let wErr = POSIXFileHelpers.writeAll(fd: outFD, bytes: outBuf, count: have)
                    if wErr != 0 { throw POSIXFileHelpers.mapErrno(wErr, path: outputPath) }
                    crc = CRC32.update(crc, bytes: outBuf, count: have)
                }
                if status == COMPRESSION_STATUS_END { break }
                if have == 0 {
                    throw FileOperationError.archiveDamaged("GZIP stream ended early.")
                }
            }
        }

        guard crc == expectedCRC && UInt32(truncatingIfNeeded: totalWritten) == expectedISize else {
            throw FileOperationError.archiveDamaged("GZIP checksum or size mismatch.")
        }
        return embeddedName
    }

    private func extractGzipMapped(
        gzipPath: String,
        allowedRoot: String,
        options: ArchiveExtractOptions,
        transactionContext: FileTransactionContext?,
        progress: (@Sendable (UInt64) -> Void)?,
        mapper: @Sendable (String) -> String?
    ) async throws -> ArchiveExtractReport {
        let tempFile = FileManager().temporaryDirectory
            .appendingPathComponent("osmium-gunzip-\(UUID().uuidString)")
            .path
        defer { _ = tempFile.withCString { Darwin.unlink($0) } }

        let embeddedName = try inflateGzipToFile(from: gzipPath, to: tempFile, maxBytes: options.limits.maxUncompressedBytes)

        // Check if inflated content is a TAR archive
        if let format = try? detectFormat(at: tempFile), format == .tar {
            return try await extractTarMapped(
                tarPath: tempFile,
                allowedRoot: allowedRoot,
                options: options,
                transactionContext: transactionContext,
                progress: progress,
                mapper: mapper
            )
        }

        // Plain single-file .gz
        let fallbackName = (POSIXFileHelpers.lastPathComponent(of: gzipPath) as NSString).deletingPathExtension
        let rawMemberName = embeddedName.flatMap { $0.isEmpty ? nil : $0 } ?? (fallbackName.isEmpty ? "data" : fallbackName)
        guard let safe = sanitizeEntryPath(rawMemberName) else {
            throw FileOperationError.pathTraversalDetected(rawMemberName)
        }
        guard let rawDest = mapper(safe) else {
            return ArchiveExtractReport(extractedFiles: 0, skippedEntries: 1, bytesWritten: 0, extractedPaths: [])
        }
        let target = try validateMappedDestination(rawDest, allowedRoot: allowedRoot)
        try FileManager().createDirectory(atPath: POSIXFileHelpers.parentPath(of: target), withIntermediateDirectories: true)

        let (_, bytes) = try POSIXFileHelpers.copyRegularFileStaged(
            from: tempFile,
            to: target,
            allowReplace: options.overwriteExisting,
            preserveXattrs: false
        )
        progress?(UInt64(max(0, bytes)))
        return ArchiveExtractReport(
            extractedFiles: 1,
            skippedEntries: 0,
            bytesWritten: UInt64(max(0, bytes)),
            extractedPaths: [target]
        )
    }

    private struct TarRawEntry {
        let name: String
        let typeFlag: UInt8
        let size: UInt64
        let mode: mode_t
        let dataOffset: UInt64
    }

    private func parseTarOctal(_ slice: ArraySlice<UInt8>) -> UInt64 {
        let str = String(bytes: slice, encoding: .ascii)?
            .trimmingCharacters(in: CharacterSet(charactersIn: " \0\r\n")) ?? ""
        return UInt64(str, radix: 8) ?? 0
    }

    private func parseTarString(_ slice: ArraySlice<UInt8>) -> String {
        let bytes = slice.prefix(while: { $0 != 0 })
        return String(bytes: bytes, encoding: .utf8) ?? String(bytes: bytes, encoding: .isoLatin1) ?? ""
    }

    private func readTarEntries(fd: Int32, fileSize: UInt64, maxEntries: Int) throws -> [TarRawEntry] {
        var entries: [TarRawEntry] = []
        var offset: UInt64 = 0
        var header = [UInt8](repeating: 0, count: 512)
        var pendingLongName: String?
        var pendingPaxPath: String?
        var pendingPaxSize: UInt64?

        while offset + 512 <= fileSize {
            let err = header.withUnsafeMutableBufferPointer { buf -> Int32 in
                POSIXFileHelpers.preadAll(fd: fd, buffer: buf.baseAddress!, count: 512, offset: off_t(offset))
            }
            if err != 0 { throw FileOperationError.archiveDamaged("Truncated TAR header.") }
            if header.allSatisfy({ $0 == 0 }) { break }

            // Verify TAR header checksum
            let storedChecksum = parseTarOctal(header[148..<156])
            var unsignedSum: UInt64 = 0
            for i in 0..<512 {
                unsignedSum += (148..<156).contains(i) ? 32 : UInt64(header[i])
            }
            guard unsignedSum == storedChecksum else {
                throw FileOperationError.archiveDamaged("Invalid TAR header checksum.")
            }

            let rawName = parseTarString(header[0..<100])
            let prefix = parseTarString(header[345..<500])
            let combinedName = prefix.isEmpty ? rawName : "\(prefix)/\(rawName)"
            let mode = mode_t(parseTarOctal(header[100..<108]))
            let size = pendingPaxSize ?? parseTarOctal(header[124..<136])
            let typeFlag = header[156]
            let dataOffset = offset + 512
            let paddedSize = ((size + 511) / 512) * 512
            guard dataOffset + paddedSize <= fileSize else {
                throw FileOperationError.archiveDamaged("TAR entry extends beyond EOF.")
            }

            if typeFlag == UInt8(ascii: "L") { // GNU long filename
                var nameBuf = [UInt8](repeating: 0, count: Int(min(size, 65_536)))
                if !nameBuf.isEmpty {
                    _ = nameBuf.withUnsafeMutableBufferPointer { buf in
                        POSIXFileHelpers.preadAll(fd: fd, buffer: buf.baseAddress!, count: buf.count, offset: off_t(dataOffset))
                    }
                    pendingLongName = parseTarString(nameBuf[...])
                }
            } else if typeFlag == UInt8(ascii: "x") { // PAX extended header
                var paxBuf = [UInt8](repeating: 0, count: Int(min(size, 65_536)))
                if !paxBuf.isEmpty {
                    _ = paxBuf.withUnsafeMutableBufferPointer { buf in
                        POSIXFileHelpers.preadAll(fd: fd, buffer: buf.baseAddress!, count: buf.count, offset: off_t(dataOffset))
                    }
                    if let text = String(bytes: paxBuf, encoding: .utf8) {
                        for line in text.split(separator: "\n") {
                            if let space = line.firstIndex(of: " ") {
                                let kv = line[line.index(after: space)...]
                                if kv.hasPrefix("path=") {
                                    pendingPaxPath = String(kv.dropFirst(5))
                                } else if kv.hasPrefix("size="), let sz = UInt64(kv.dropFirst(5)) {
                                    pendingPaxSize = sz
                                }
                            }
                        }
                    }
                }
            } else {
                if entries.count >= maxEntries {
                    throw FileOperationError.archiveLimitExceeded("TAR contains more than \(maxEntries) entries.")
                }
                let finalName = pendingPaxPath ?? pendingLongName ?? combinedName
                pendingLongName = nil
                pendingPaxPath = nil
                pendingPaxSize = nil
                entries.append(TarRawEntry(name: finalName, typeFlag: typeFlag, size: size, mode: mode, dataOffset: dataOffset))
            }
            offset = dataOffset + paddedSize
        }
        return entries
    }

    private func extractTarMapped(
        tarPath: String,
        allowedRoot: String,
        options: ArchiveExtractOptions,
        transactionContext: FileTransactionContext?,
        progress: (@Sendable (UInt64) -> Void)?,
        mapper: @Sendable (String) -> String?
    ) async throws -> ArchiveExtractReport {
        let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: tarPath, flags: O_RDONLY)
        guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: tarPath) }
        defer { Darwin.close(fd) }

        guard let st = POSIXFileHelpers.fstatItem(fd: fd) else {
            throw POSIXFileHelpers.mapErrno(errno, path: tarPath)
        }
        let entries = try readTarEntries(fd: fd, fileSize: UInt64(max(0, st.st_size)), maxEntries: options.limits.maxEntries)

        // Pre-flight validation
        var safeNames: [String] = []
        var totalDeclared: UInt64 = 0
        for entry in entries {
            var cleaned = entry.name
            while cleaned.hasPrefix("./") { cleaned = String(cleaned.dropFirst(2)) }
            if cleaned == "." || cleaned.isEmpty {
                safeNames.append("")
                continue
            }
            guard let safe = sanitizeEntryPath(cleaned) else {
                throw FileOperationError.pathTraversalDetected(entry.name)
            }
            if safe.split(separator: "/").count > options.limits.maxPathDepth ||
                safe.utf8.count > options.limits.maxPathBytes {
                throw FileOperationError.archiveLimitExceeded("TAR entry path exceeds depth/length limit: \(entry.name)")
            }
            totalDeclared &+= entry.size
            if totalDeclared > options.limits.maxUncompressedBytes {
                throw FileOperationError.archiveLimitExceeded("TAR total size exceeds maxBytes.")
            }
            safeNames.append(safe)
        }

        let fm = FileManager()
        let copyBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: Self.chunkSize)
        defer { copyBuf.deallocate() }

        var extractedFiles = 0
        var skippedEntries = 0
        var bytesWritten: UInt64 = 0
        var extractedPaths: [String] = []
        var backupVersionIDs: [UUID] = []

        for (idx, entry) in entries.enumerated() {
            if Task.isCancelled { throw FileOperationError.cancelled }
            let rel = safeNames[idx]
            if rel.isEmpty { continue }
            if options.ignoreMacOSMetadata && (rel == "__MACOSX" || rel.hasPrefix("__MACOSX/")) {
                skippedEntries += 1
                continue
            }
            // Skip symlinks ('2') and hardlinks ('1')
            if entry.typeFlag == UInt8(ascii: "1") || entry.typeFlag == UInt8(ascii: "2") {
                skippedEntries += 1
                continue
            }
            guard let rawMapped = mapper(rel) else {
                skippedEntries += 1
                continue
            }
            let target = try validateMappedDestination(rawMapped, allowedRoot: allowedRoot)

            if entry.typeFlag == UInt8(ascii: "5") || entry.name.hasSuffix("/") {
                try fm.createDirectory(atPath: target, withIntermediateDirectories: true)
                continue
            }
            guard entry.typeFlag == 0 || entry.typeFlag == UInt8(ascii: "0") else {
                skippedEntries += 1
                continue
            }

            let parent = POSIXFileHelpers.parentPath(of: target)
            try fm.createDirectory(atPath: parent, withIntermediateDirectories: true)
            let exists = POSIXFileHelpers.lstatItem(at: target) != nil
            if exists && !options.overwriteExisting {
                throw FileOperationError.alreadyExists(target)
            }

            var prepared: PreparedFileTransaction?
            if exists {
                prepared = try await FileTransactionBridge.prepareMutation(
                    at: target,
                    expectedAfterExisted: true,
                    backupDirection: .preWriteBackup,
                    context: transactionContext
                )
                await FileTransactionBridge.markWriting(&prepared, context: transactionContext)
            }

            let stagePath = POSIXFileHelpers.appendingComponent(".osmium-tar-\(UUID().uuidString)", to: parent)
            let outFD = stagePath.withCString {
                Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, Self.safePosixMode(entry.mode, isDirectory: false))
            }
            guard outFD >= 0 else { throw POSIXFileHelpers.mapErrno(errno, path: stagePath) }
            var ok = false
            defer {
                Darwin.close(outFD)
                if !ok { _ = stagePath.withCString { Darwin.unlink($0) } }
            }

            var remaining = entry.size
            var readPos = off_t(entry.dataOffset)
            while remaining > 0 {
                if Task.isCancelled { throw FileOperationError.cancelled }
                let chunk = Int(min(remaining, UInt64(Self.chunkSize)))
                let rErr = POSIXFileHelpers.preadAll(fd: fd, buffer: copyBuf, count: chunk, offset: readPos)
                if rErr != 0 { throw FileOperationError.archiveDamaged("TAR read failed.") }
                let wErr = POSIXFileHelpers.writeAll(fd: outFD, bytes: copyBuf, count: chunk)
                if wErr != 0 { throw POSIXFileHelpers.mapErrno(wErr, path: stagePath) }
                readPos += off_t(chunk)
                remaining -= UInt64(chunk)
                bytesWritten += UInt64(chunk)
                if bytesWritten > options.limits.maxUncompressedBytes {
                    throw FileOperationError.archiveLimitExceeded("TAR extraction exceeded maxBytes.")
                }
                progress?(bytesWritten)
            }

            if Darwin.fsync(outFD) != 0 { throw POSIXFileHelpers.mapErrno(errno, path: stagePath) }
            let rc = stagePath.withCString { cSrc in
                target.withCString { cDst in
                    Darwin.rename(cSrc, cDst)
                }
            }
            if rc != 0 { throw POSIXFileHelpers.mapErrno(errno, path: target) }
            ok = true

            if exists {
                _ = try await FileTransactionBridge.commitMutation(&prepared, finalExisted: true, context: transactionContext)
                if let vid = prepared?.backupVersionID { backupVersionIDs.append(vid) }
            }
            extractedFiles += 1
            extractedPaths.append(target)
        }

        return ArchiveExtractReport(
            extractedFiles: extractedFiles,
            skippedEntries: skippedEntries,
            bytesWritten: bytesWritten,
            extractedPaths: extractedPaths,
            backupVersionIDs: backupVersionIDs
        )
    }

    // MARK: - Listing & Member Reading (`archiveMemberNames` & `readArchiveMember`)

    public func listEntries(at rawArchivePath: String) throws -> [ArchiveEntryInfo] {
        let path = POSIXFileHelpers.canonicalVarPath(rawArchivePath)
        let format = try detectFormat(at: path)

        switch format {
        case .zip:
            let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
            guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: path) }
            defer { Darwin.close(fd) }
            guard let st = POSIXFileHelpers.fstatItem(fd: fd) else {
                throw POSIXFileHelpers.mapErrno(errno, path: path)
            }
            let rawEntries = try readZipDirectory(fd: fd, fileSize: UInt64(max(0, st.st_size)), maxEntries: ArchiveLimits.defaultMaxEntries)
            return rawEntries.map { entry in
                let ts = Self.unixTime(dosTime: entry.dosTime, dosDate: entry.dosDate)
                return ArchiveEntryInfo(
                    name: entry.name,
                    safeRelativePath: sanitizeEntryPath(entry.name),
                    isDirectory: entry.isDirectory,
                    isSymlink: entry.isSymlink,
                    uncompressedSize: entry.uncompressedSize,
                    compressedSize: entry.compressedSize,
                    crc32: entry.crc,
                    compressionMethod: entry.method,
                    posixMode: entry.isUnixMade ? UInt16(entry.unixMode & 0o7777) : nil,
                    modifiedAt: ts > 0 ? Date(timeIntervalSince1970: TimeInterval(ts)) : nil,
                    isEncrypted: entry.isEncrypted
                )
            }

        case .tar:
            let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
            guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: path) }
            defer { Darwin.close(fd) }
            guard let st = POSIXFileHelpers.fstatItem(fd: fd) else {
                throw POSIXFileHelpers.mapErrno(errno, path: path)
            }
            let rawEntries = try readTarEntries(fd: fd, fileSize: UInt64(max(0, st.st_size)), maxEntries: ArchiveLimits.defaultMaxEntries)
            return rawEntries.map { entry in
                ArchiveEntryInfo(
                    name: entry.name,
                    safeRelativePath: sanitizeEntryPath(entry.name),
                    isDirectory: entry.typeFlag == UInt8(ascii: "5") || entry.name.hasSuffix("/"),
                    isSymlink: entry.typeFlag == UInt8(ascii: "2"),
                    uncompressedSize: entry.size,
                    compressedSize: entry.size,
                    crc32: 0,
                    compressionMethod: 0,
                    posixMode: UInt16(entry.mode & 0o7777),
                    modifiedAt: nil,
                    isEncrypted: false
                )
            }

        case .tarGz, .gzip:
            let tempFile = FileManager().temporaryDirectory.appendingPathComponent("osmium-list-\(UUID().uuidString)").path
            defer { _ = tempFile.withCString { Darwin.unlink($0) } }
            let embeddedName = try inflateGzipToFile(from: path, to: tempFile, maxBytes: ArchiveLimits.defaultMaxUncompressedBytes)
            if let innerFormat = try? detectFormat(at: tempFile), innerFormat == .tar {
                return try listEntries(at: tempFile)
            }
            let size = POSIXFileHelpers.lstatItem(at: tempFile).map { UInt64(max(0, $0.st_size)) } ?? 0
            let name = embeddedName ?? (POSIXFileHelpers.lastPathComponent(of: path) as NSString).deletingPathExtension
            return [
                ArchiveEntryInfo(
                    name: name,
                    safeRelativePath: sanitizeEntryPath(name),
                    isDirectory: false,
                    isSymlink: false,
                    uncompressedSize: size,
                    compressedSize: POSIXFileHelpers.lstatItem(at: path).map { UInt64(max(0, $0.st_size)) } ?? 0,
                    crc32: 0,
                    compressionMethod: 8,
                    posixMode: nil,
                    modifiedAt: nil,
                    isEncrypted: false
                )
            ]
        }
    }

    public func readMember(
        at rawArchivePath: String,
        memberName rawMemberName: String,
        maxSize: Int
    ) throws -> Data? {
        guard maxSize > 0 else { return nil }
        var normalizedTarget = rawMemberName
        while normalizedTarget.hasPrefix("./") {
            normalizedTarget = String(normalizedTarget.dropFirst(2))
        }
        guard let safeTarget = sanitizeEntryPath(normalizedTarget) else {
            throw FileOperationError.pathTraversalDetected(rawMemberName)
        }

        let path = POSIXFileHelpers.canonicalVarPath(rawArchivePath)
        let format = try detectFormat(at: path)

        guard format == .zip else {
            // For tar / tarGz: scan tar entries
            if format == .tar {
                let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
                guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: path) }
                defer { Darwin.close(fd) }
                guard let st = POSIXFileHelpers.fstatItem(fd: fd) else { return nil }
                let entries = try readTarEntries(fd: fd, fileSize: UInt64(max(0, st.st_size)), maxEntries: ArchiveLimits.defaultMaxEntries)
                for entry in entries {
                    var name = entry.name
                    while name.hasPrefix("./") { name = String(name.dropFirst(2)) }
                    guard sanitizeEntryPath(name) == safeTarget else { continue }
                    guard entry.size <= UInt64(maxSize) else { return nil }
                    var data = Data(count: Int(entry.size))
                    if entry.size > 0 {
                        let rErr = data.withUnsafeMutableBytes { raw -> Int32 in
                            POSIXFileHelpers.preadAll(
                                fd: fd,
                                buffer: raw.bindMemory(to: UInt8.self).baseAddress!,
                                count: Int(entry.size),
                                offset: off_t(entry.dataOffset)
                            )
                        }
                        guard rErr == 0 else { return nil }
                    }
                    return data
                }
            }
            return nil
        }

        let (fd, err) = POSIXFileHelpers.openRegularNoFollow(at: path, flags: O_RDONLY)
        guard fd >= 0 else { throw POSIXFileHelpers.mapErrno(err, path: path) }
        defer { Darwin.close(fd) }
        guard let st = POSIXFileHelpers.fstatItem(fd: fd) else { return nil }
        let fileSize = UInt64(max(0, st.st_size))
        let entries = try readZipDirectory(fd: fd, fileSize: fileSize, maxEntries: ArchiveLimits.defaultMaxEntries)

        for entry in entries {
            guard !entry.isDirectory, !entry.isSymlink, !entry.isEncrypted else { continue }
            var candidate = entry.name
            while candidate.hasPrefix("./") { candidate = String(candidate.dropFirst(2)) }
            guard sanitizeEntryPath(candidate) == safeTarget else { continue }
            guard entry.uncompressedSize <= UInt64(maxSize) else { return nil }

            var buffer = Data()
            buffer.reserveCapacity(Int(entry.uncompressedSize))
            var written: UInt64 = 0
            try extractZipEntryData(
                fd: fd,
                fileSize: fileSize,
                entry: entry,
                maxBytes: UInt64(maxSize),
                totalWritten: &written,
                progress: nil
            ) { ptr, count in
                buffer.append(ptr, count: count)
            }
            return buffer
        }
        return nil
    }
}
